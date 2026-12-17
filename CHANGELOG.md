## 0.5.0

- **Breaking:** Remove RagKit (`/ragkit/*`), the `ApiConfig.ragkitPath` and `ApiConfig.serviceEmbeddings` constants,
  `KernelBootstrapResult.syncEmbeddingsFromServiceLocator` and the `embeddings*` / `requireEmbeddings` parameters of the
  kernel bootstrap helpers. `GET /ready` no longer reports `embeddingsReady`.
- **Breaking:** DiscoveryKit and TransferKit remove app registration and incoming transfer policy and history APIs.
  Nearby device queries and file sending remain available.
- **Breaking:** App-owned OpenTool servers now register over loopback HTTP via `POST /appkit/opentool/register`.
  The AppKit subscription channel no longer relays OpenTool calls.
- Require `agentos_kernel` 0.3.1 or later in the 0.3 series. Embedding models
  stay available through `/modelkit/embedding/*`, app model registration
  (`task=embedding`), platform models and custom remote models.
- `GET /modelkit/models` entries of system models (`source` = `platform`) now carry the billing fields of the AgentOS
  server's model list, with the same names and values: `billingType` (`free`, `in plan`, `pay as you go` or
  `benefit card`), `cardName` (the benefit card, only for `benefit card`; it is the only identifier of a card) and
  `planNameZh` / `planNameEn` (the plan, only for `free` and `in plan`). The fields are omitted when unknown and for
  local, custom and app models. A benefit card model keeps `source` = `platform` and its plain `name` / `alias`, so
  tell same-named models apart by `billingType` / `cardName` or call them by `id`. `LlmModelInfo` gained the
  `billingType` (`LlmModelBillingType`), `cardName`, `planNameZh` and `planNameEn` fields and `billingJson`.
  `LlmModelBillingType` is `free`, `inPlan`, `payAsYouGo` and `benefitCard`.
- System models are listed in a default billing order: `free`, `in plan`, `pay as you go`, then models of unknown
  billing type, with `benefit card` models last; models of one type keep their order. The runtime sorts them when it
  builds the model list, and `sortByBillingType` / `LlmModelBillingType.defaultOrderOf` expose the same rule.
- ModelKit chat now relays the Anthropic Messages (`/modelkit/chat/v1/messages`,
  `/messages/count_tokens`) and OpenAI Responses (`/modelkit/chat/v1/responses`)
  APIs in addition to Chat Completions. The protocol is selected by request
  path and bodies are passed through without conversion.
- Remote routes resolve provider specific endpoints and credential schemes
  (`x-api-key` / `Authorization: Bearer`, `anthropic-version`,
  `x-dashscope-sse`) for OpenAI, Anthropic, DeepSeek, Qwen, GLM, Kimi, MiniMax,
  Doubao and Hunyuan hosts; other hosts keep generic path appending. Official
  hosts lacking a protocol are rejected with `400` / `unsupported_protocol`.
- Chat Completions compatibility shims (SSE re-framing, reasoning field,
  null-content and `reasoning_content` fixes) no longer touch the other
  protocols, and the context-length error rewrite is skipped for Messages.
  Gateway generated errors and stream metrics follow the requested protocol.
- CORS now allows the `x-api-key`, `anthropic-version` and `anthropic-beta`
  request headers.
- ModelKit routes registered models using their declared `modelEndpoints` and
  saved provider settings. Registered Realtime models use WebSocket sessions at
  `/modelkit/realtime/v1/realtime`.

## 0.4.0

- First release on pub.dev.
- Single-entry API Gateway built on `shelf` that exposes the AgentOS Kits:
  AgentKit, CronKit, RagKit, ToolKit, AppKit, ModelKit, HarnessKit, AuthKit,
  DiscoveryKit and TransferKit.
- App-owned OpenTool registration and lifecycle management for third-party Apps.
- HarnessKit routing scoped by the AppKit token `bundleId`, with per-run
  `toolPolicy` support and injectable `HarnessKitClientRegistry`.
- Task-oriented ModelKit services (chat, embedding, ASR, TTS, decision) with
  `maxOutputTokens` fallback handling.
- Documented HTTP API reference in `API.md` and `API-zh_CN.md`.
