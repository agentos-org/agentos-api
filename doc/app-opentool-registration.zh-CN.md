# App 自有 OpenTool 的本机 HTTP 注册

App 在 Windows 和 macOS 上使用同一套 HTTP 协议。App 自己启动 OpenTool Server，绑定 `127.0.0.1` 和系统分配的端口。AppKit 的 `opentoolServers` 字段仍用来查找 Daemon 已安装的服务。

1. 调用 `POST /appkit/register` 获取 AppKit token，用它建立本机 `GET /appkit/subscribe` SSE 订阅，等待 `welcome`。已订阅的 App 直接复用当前订阅。
2. 为这次订阅生成 32 个密码学随机字节，编码为 64 个小写十六进制字符作为 `callbackKey`，只保存在内存。让回调服务先启用这个密钥。
3. 用该订阅的 Bearer token 调用 `POST /appkit/opentool/register`。请求体如下，`port` 为实际监听端口，`callbackKey` 为上述随机字符串。

```json
{
  "bundleId": "com.example.vitul",
  "name": "Vitul Example",
  "version": "0.1.0",
  "port": 52140,
  "callbackKey": "<64 个小写十六进制字符>",
  "rpc": {"protocol": "opentool", "version": 2, "basePath": "/opentool", "discovery": "runtime"}
}
```

Gateway 从当前订阅核对 bundle ID，仅受理本机回环连接。宿主固定回调 `http://127.0.0.1:<port><basePath>/`，忽略客户端的主机名和转发头。注册先检查版本，再校验 schema。成功返回 HTTP 200 和 `{"toolId":"app:com.example.vitul"}`。同一订阅重新注册会在校验成功后替换旧实例。订阅结束时 App 应立即停用密钥，重连后生成新密钥并重新注册。

## 验证回调实例

每条新的 HTTP/1.1 连接先发送 `HEAD <basePath>/version`，携带 `X-AgentOS-Challenge`。值是 64 个随机的小写十六进制字符。服务返回 204 和 `X-AgentOS-Proof`，保持 TCP 连接。证明值的计算为：

```text
lowercaseHex(HMAC-SHA256(key = ASCII(callbackKey), message = ASCII(challenge)))
```

这一步只传挑战值。验证成功后 Desktop 在**同一条 TCP 连接**上发出实际请求，携带 `Authorization: Bearer <callbackKey>`。连接关闭后必须重新验证，禁止 HTTP 自动重定向、代理和未经验证的重连。这样另一个进程接管端口时无法取得调用凭据或函数参数。服务要验证所有业务请求的 Bearer，禁止记录密钥、订阅 token 或请求头。App 应连接受信任的本机 Gateway。本机制以用户确认的自报 bundle ID 保存函数授权，不验证应用签名。

## OpenTool 与 ToolKit

服务实现 `GET /version`、`GET /load`、`POST /call` 和 `POST /streamCall`，均相对于注册的 basePath。调用体使用 OpenTool 的 `jsonrpc: "2.0.0"`、`id`、`method`、`params`。普通结果使用 JSON，流式结果为 `text/event-stream`。支持 OpenTool schema 1.0.0 和 1.1.0。会话和端点健康检查决定在线状态。宿主控制逐函数授权，并在撤销、订阅结束或端点失效时终止相应调用。

本机 ToolKit 客户端继续使用 `/toolkit/list` 和 `/toolkit/{toolId}/{load,call,streamCall}`。Gateway 合并 Daemon 和已授权 App 的工具列表，向调用方隐藏回调端口和密钥。
