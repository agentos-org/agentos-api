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
