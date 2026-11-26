## Unreleased

- **Breaking:** Remove RagKit (`/ragkit/*`), the `ApiConfig.ragkitPath` and `ApiConfig.serviceEmbeddings` constants,
  `KernelBootstrapResult.syncEmbeddingsFromServiceLocator` and the `embeddings*` / `requireEmbeddings` parameters of the
  kernel bootstrap helpers. `GET /ready` no longer reports `embeddingsReady`.
- Require `agentos_kernel` 0.3.0. Embedding models stay available through `/modelkit/embedding/*`, app model
  registration (`task=embedding`), platform models and custom remote models.
- `GET /modelkit/models` entries of system models (`source` = `platform`) that are not benefit card models now carry
  `billingType` (`free`, `plan` or `payAsYouGo`), omitted when unknown and for every other model (benefit card, local,
  custom and app models). `LlmModelInfo` gained the `billingType` field (`LlmModelBillingType`) and `billingJson`.
- `GET /modelkit/models` entries of models served through a benefit card now carry the flat fields
  `isBenefitCard`, `benefitCardId` and `benefitCardName` (omitted for other models), like the app model fields.
  Their `source` stays `platform` and `name` / `alias` are unchanged, so tell same-named models apart by these
  fields or call them by `id`. `LlmModelInfo` gained the matching `isBenefitCard`, `benefitCardId` and
  `benefitCardName` constructor fields.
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
