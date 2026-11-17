# App 自有 OpenTool 注册契约

本文件是 `agentos-api` 定义的 App 后端注册、ToolKit 调用及流式事件契约。它适用于提供受控本机传输并实现 `AppOpenToolProvider` 的宿主；具体传输路径、对端身份验证、授权和后端生命周期由宿主决定。此协议不同于 AppKit `opentoolServers`（启动 daemon 已知的 server）；本机后端注册需要绑定同一 App 的 AppKit HTTP 订阅。工具标识为 `app:<bundleId>`；一个宿主可以同时提供 daemon 工具和 App 工具。

`agentos_api.dart` 导出 `AppOpenToolDeclaration`、`AppOpenToolChannel`、`AppOpenToolSession` 和传输无关的 `AppOpenToolProvider` / `AppOpenToolBackend`。Gateway 实现 ToolKit 的 HTTP/SSE 映射，宿主负责提供当前在线的 backend 和执行逐函数授权；provider 不接收 Shelf 请求或响应。该接口尚未发布，替换了原来的 Shelf 型 provider 接口，尚未同步的宿主需相应更新。

## Desktop 的传输及握手

macOS Desktop 写入的 `registry.json` 为 `{ "protocol": 1, "transport": "unix", "path": "...", "desktopPid": 123 }`，目录权限 `0700`、文件和 socket 权限 `0600`。描述文件只用于发现地址，双方必须通过操作系统查询 peer 身份并验证；不能相信注册帧或该文件中自报的身份。Desktop 从 socket 读取 peer UID/PID，由 macOS Swift 原生通道核验当前用户和可执行文件路径，再通过 SHA-256 将用户确认绑定到实际进程；文件权限使用系统 `chmod` 设置。示例 App 反过来验证同一用户、peer PID 和 Desktop 的受信签名或显式开发指纹。运行于解释器、动态加载不可信代码或允许其他进程控制的后端仍需要 App 自己做好隔离。

socket 消息为 **4 字节大端长度 + UTF-8 JSON 对象**，注册帧最大 64 KiB，注册后单帧最大 16 MiB。连接建立后 App 发送：

```json
{"type":"register","protocol":1,"appKitToken":"<当前 AppKit 订阅的 token>","bundleId":"com.example.vitul","name":"Vitul Example","version":"0.1.0","rpc":{"protocol":"opentool","version":2,"basePath":"/opentool","discovery":"runtime"}}
```

Desktop 返回 `{"type":"registered","protocol":1}` 表示传输注册已接受；Desktop 随后读取版本及 schema，校验通过后才会在设置中显示。无效注册可收到 `rejected`，身份冲突返回 `identity_conflict`。`discovery: "static"` 时必须提供非空 `systemMethods`；`runtime` 且未指定 `systemMethods` 时使用 schema 中的函数。两种方式都仍需逐函数用户授权。

App 先通过 AppKit 注册并建立本机 `/subscribe`，等收到 `welcome`，再通过受保护的进程间通道把该订阅实际使用的 bearer token 交给持有 OpenTool socket 的原生后端。注册帧的 `appKitToken` 是连接归属证明，只能发送给已验证身份的宿主；不要写入日志、配置、环境变量、schema、Agent 请求或工具结果。AppKit token 由宿主使用安全随机数生成，它不是用户的平台账号凭据。`bundleId` 必须与此 token 及活跃订阅匹配；来自远端的订阅不能为 Desktop App 工具注册。被后端绑定的订阅不会被另一个自称相同 bundle ID 的 token 替换。

AppKit `/subscribe` 或 OpenTool socket 任一断开时，Desktop 立即撤销该工具并结束进行中的调用；授权记录仍保留。重连时 App 必须恢复 AppKit 订阅、获取该订阅当前的 token 并重新注册后端。Desktop 重新核验本机进程、`version` 和 `load`；只恢复 schema 仍包含的已授权函数。订阅与后端均按具体连接代次绑定，旧连接的延迟关闭不能撤销新连接。相同身份的后端重复注册会替换旧连接；不同身份不能继承授权。

使用 `shelf_io` 的宿主在停止或替换 Gateway 时必须调用共享 `AppKitService.closeSubscriptions()`：为了及时感知断开，SSE 使用从 HTTP server 分离的 socket，单独关闭 `HttpServer` 不会自动关闭这些连接。关闭后的 AppKitService 不再接受新订阅；重启应创建新实例。Desktop 监听 Gateway 状态并在重启后把工具管理器绑定到新的 AppKitService。非 `shelf_io` 的自定义适配器若不支持 socket hijack，会回退到普通响应流，其对断线的发现时间由适配器决定。

Desktop 通过 `{"type":"request","id":"1","operation":"load"}` 发送请求，App 用相同传输 `id` 返回 `{"type":"response","id":"1","status":200,"body":{...}}`。`version`、`load` 的 body 分别为 OpenTool 版本及 schema；`call` 和 `streamCall` 请求的 body 为 `{"jsonrpc":"2.0.0","id":"调用 ID","method":"函数名","params":{}}`，普通调用响应 body 是带相同调用 ID 的 JSON-RPC 结果或错误。`streamCall` 先返回成功 response，再依次发 `event` 帧和 `end`：

```json
{"type":"event","id":"2","event":"DATA","data":{"jsonrpc":"2.0.0","id":"调用 ID","result":{"value":42}}}
{"type":"event","id":"2","event":"DONE","data":{"DONE":"函数名"}}
{"type":"end","id":"2"}
```

支持 `START`、`DATA`、`ERROR`、`DONE` 事件；`DATA`/`ERROR` 的 data 使用 JSON-RPC 对象。Desktop 对 AppKit SSE 的 socket 关闭信号直接失效，不等待心跳；对于操作系统尚未报告的半开连接无法保证瞬时发现。OpenTool socket 另有健康检查：Desktop 每 5 秒发送 `ping`，App 必须回复 `pong`；约 15 秒没有收到任何帧则失效。Desktop 可发送 `{"type":"cancel","id":"..."}`，App 应取消对应工作。每个连接最多 32 个并发请求，调用和首个流响应最长 90 秒，流最多 30 分钟且最长 90 秒无事件；流缓冲与事件大小受限。协议实现细节以示例代码为准。


## ToolKit Gateway 和宿主职责

Gateway 对通过宿主策略的请求，把 `app:<bundleId>` 的 `load`、`call`、`streamCall` 转换为 `AppOpenToolBackend` 方法，并把调用结果转为 ToolKit JSON 和 SSE；不会把 AppKit token 或调用者 HTTP 头传递给 backend。返回 schema 的 `server` 地址指向 Gateway，不暴露 App 提供的地址或私有头。`loopbackOnly` provider 仅对直接来自回环地址的请求提供 App 工具；`internalOnly` provider 仅向持有宿主签发的内部 ToolKit 凭据的调用方提供工具。Desktop 同时启用两项限制；通过公开 AppKit 注册取得 token 不会获得内部权限，即使自称相同 bundle ID 也不例外。宿主发送生命周期事件时应相应设置 `localOnly` 和 `internalOnly`。本机连接从 socket 元数据判断，不信任转发头；内部凭据不会转发给 daemon。daemon 工具仍独立处理。

宿主在接收 socket 前必须根据操作系统凭证验证对端身份，再读取注册；不能信任注册帧自称的 `bundleId`。首次注册不代表获得函数调用权限：宿主需要确认身份、保存和检查逐函数授权；被撤销的函数不能继续调用，其正在进行的流式调用应取消。后端只在版本和 schema 加载成功并且持有有效连接时可用；断连或心跳超时要删除在线状态并通知可见的订阅者。重复注册、更新身份和 App 重启策略由宿主定义。

macOS Desktop 首版不按需启动 App，窗口关闭后只有 AppKit 订阅和后端连接仍然存活才可用。普通 App 无法直接通过 ToolKit 发现、调用或订阅这些 App 工具；经授权的内部 Harness 可以使用它们，但通过 Harness 驱动的远程操作不属于逐远程用户的隔离边界。Desktop 如何安装和运行，以及 Vitul 0.5.x 的实际集成步骤和可运行 Rust 示例，见 `agentos-desktop/docs/app-opentool.zh-CN.md`。Windows、Linux 及开启 App Sandbox 的 App 尚未验证。
