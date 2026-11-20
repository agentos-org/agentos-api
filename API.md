# AgentOS HTTP API

Base URL: `http://<host>:<port>` (default port: `8888`).

## Authentication

Bearer token is required for all `/agentkit/*`, `/cronkit/*`, `/ragkit/*`,
`/harnesskit/*`,
`/authkit/*`, `/discoverykit/*`, `/transferkit/*`, and `/notifykit/*` routes,
and for `GET /appkit/subscribe`.

For `/cronkit/*`, the bearer token must be an AppKit-issued token from
`POST /appkit/register`. Cron task ownership is isolated by the token's
resolved app identity. Reads are shared within the same effective
`appGroupId`, while writes stay restricted to the owner `bundleId`.

For `/ragkit/*`, the bearer token must also be an AppKit-issued token from
`POST /appkit/register`. Rag base ownership is stored on the base metadata:
write operations are restricted to the owner `bundleId`, while reads and query
are shared within the same effective `appGroupId`.

For `/authkit/*`, most endpoints require an AppKit-issued bearer token. The
exception is `GET /authkit/userinfo`, which requires an AuthKit-issued
access token obtained through the authorization flow.

For `/discoverykit/*` and `/transferkit/*`, the bearer token must be an
AppKit-issued token from `POST /appkit/register`.

For `/harnesskit/*`, the bearer token must be an AppKit-issued token from
`POST /appkit/register`. Every valid AppKit token can use the shared host
runtime; Apps do not declare `harnessKit` or register separately. The Gateway
replaces the AppKit token with the sidecar-only token and logically isolates
external Apps' threads, runs, and event access by the AppKit token's
`bundleId`. The built-in Harness and Shell sidebar keep using the default
namespace and share their existing history. Apps can register, manage and bind
their own local workspaces without a directory approval prompt. Only the built-in
Harness App can switch the engine, access the global operational snapshot and
change host Harness settings. External Apps may fork only their own scoped threads.
AppKit bundle IDs are caller-declared and do not prevent malicious impersonation.
Apps call this
Gateway API and do not provide a Harness HTTP server. Each run supplies its own
tool policy. AppKit token validity controls access; stopping an App backend does
not stop the shared runtime. Legacy threads without recorded App ownership
remain in the default namespace and are not automatically assigned to an
external App.

```
Authorization: Bearer <token>
```

## AgentKit (LiteAgent-Compatible Gateway)

AgentKit exposes LiteAgent-compatible routes and executes them via
LiteAgent SDK. Default LiteAgent endpoint is
`http://127.0.0.1:9527/api/v1` from `DefaultServiceLocator`.
All routes below require a Bearer token.
If backend/sdk operation fails, the gateway may return `502`.

### Schemas

#### LLMConfig

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `modelId` | `string` | No | AgentKit-only model registry ID. Supported by `/agentkit/initSession`, `/agentkit/initSimple`, `/agentkit/chat`, and `/agentkit/chat/simple`. When provided, AgentKit resolves it into a concrete `llmConfig`, writes the resolved model name to `model`, and fills `baseUrl`, `apiKey`, `provider`, `adapter`, and `contextWindowSize` when available. It may replace the direct `baseUrl`/`model` fields. |
| `provider` | `string` | No | LLM provider. Supported values are `openai` and `lite_oneapi`; when omitted, LiteAgent uses its default provider. |
| `baseUrl` | `string` | Yes | LLM endpoint base URL. |
| `apiKey` | `string` | Yes | LLM API key. |
| `model` | `string` | Yes | Model name. |
| `adapter` | `string` | No | Upstream protocol/provider adapter used with `provider=lite_oneapi`, such as `openai`, `deepseek`, `glm`, `kimi`, `mimo`, `minimax`, or `qwen`. |
| `temperature` | `number` | No | Sampling temperature. |
| `maxTokens` | `number` | No | Max tokens. |
| `contextWindowSize` | `number` | No | Context window size. |
| `topP` | `number` | No | Top-p. |
| `supportsToolCall` | `boolean` | No | Whether tool calling is supported. |
| `supportsReasoning` | `boolean` | No | Whether reasoning mode is supported. |

#### ApiKey

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `type` | `string` | Yes | `basic`, `bearer`, or `original`. |
| `apiKey` | `string` | Yes | API key string. |

#### OpenSpec

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `openSpec` | `string` | Yes | JSON spec string. |
| `protocol` | `string` | Yes | `openapi`, `jsonrpcHttp`, `opentool`, `mcpStdio`, `mcpHttp`. |
| `serverUrl` | `string` | No | Override server URL. |
| `apiKey` | `ApiKey` | No | API key config. |

#### CallbackOpenTool

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `opentool` | `string` | Yes | OpenTool JSON. |
| `timeout` | positive integer | No | External callback timeout in seconds. AgentKit stores this per session; omitted or invalid values use the gateway-compatible default of 300 seconds. |

#### Capability

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `llmConfig` | `LLMConfig` | No | LLM config. If omitted, gateway may inject an available config from kernel. |
| `systemPrompt` | `string` | Yes | System prompt. |
| `skills` | `string[]` | No | Complete Agent Skills markdown documents forwarded to LiteAgent. Each item should follow the `SKILL.md` format. |
| `openSpecList` | `OpenSpec[]` | No | Tool specs. |
| `callbackOpenTool` | `CallbackOpenTool` | No | Client callback tool. |
| `subAgentList` | `Agent[]` | No | Inline sub-agents. Each entry can contain a recursively nested `Capability`; runtime session IDs are generated by the server. |
| `timeoutSeconds` | `number` | No | Default `3600`. |
| `taskPipelineStrategy` | `string` | No | `parallel`, `serial`, `reject`. |
| `toolPipelineStrategy` | `string` | No | `parallel`, `serial`, `reject`. |
| `auto` | `boolean` | No | Auto-run tasks. |
| `llmConfigList` | `LLMConfig[]` | No | Candidate LLM configs for model selection/fallback. |
| `enableThinking` | `boolean` | No | Enable reasoning output. |
| `toolReturnPackMinLength` | `number` | No | Minimum packed length before returning tool output. |
| `maxLlmRequests` | `number` | No | Maximum LLM requests per tool task. Defaults to `64`; non-positive values use the server default. |
| `maxToolRounds` | `number` | No | Maximum tool-call rounds per task. Defaults to `16`; non-positive values use the server default. |
| `maxToolCalls` | `number` | No | Maximum total tool calls per task. Defaults to `64`; non-positive values use the server default. |
| `maxConsecutiveIdenticalToolRounds` | `number` | No | Maximum consecutive rounds with identical tool names and canonical arguments. Defaults to `3`; non-positive values use the server default. |
| `maxTaskDurationSeconds` | `number` | No | Maximum duration of a tool task in seconds. Defaults to `300`; non-positive values use the server default. |

#### SimpleCapability

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `llmConfig` | `LLMConfig` | No | LLM config. If omitted, gateway may inject an available config from kernel. |
| `systemPrompt` | `string` | Yes | System prompt. |
| `skills` | `string[]` | No | Complete Agent Skills markdown documents forwarded to LiteAgent. Each item should follow the `SKILL.md` format. |

#### Agent

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `name` | `string` | Yes | Inline agent name. |
| `capability` | `Capability` | Yes | Inline agent capability. |

#### Session

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `sessionId` | `string` | Yes | Session ID. |

#### SessionTask

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `sessionId` | `string` | Yes | Session ID. |
| `taskId` | `string` | No | Task ID. |

#### Content

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `type` | `string` | Yes | `text` or `imageUrl`. |
| `message` | `string` | Yes | Text or image URL/base64. |

#### UserTask

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `content` | `Content[]` | Yes | Message content list. |
| `isChunk` | `boolean` | No | Emit chunk events when true. |
| `extraSystemPrompt` | `string` | No | Extra system prompt applied for this task only. |
| `llmConfig` | `LLMConfig` | No | Per-task LLM override. |

#### ToolReturn

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `id` | `string` | Yes | Tool call ID. |
| `result` | `object` | Yes | Tool result payload. |

#### EventToolReturn

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `event` | `string` | Yes | Stream event name. |
| `toolReturn` | `ToolReturn` | Yes | Tool return payload. |

#### AgentMessage

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `sessionId` | `string` | Yes | Session ID. |
| `originalTaskId` | `string` | Yes | Root task ID. For older LiteAgent payloads, this falls back to `taskId`. |
| `parentTaskId` | `string` | No | Parent task ID. |
| `taskId` | `string` | Yes | Task ID. |
| `role` | `string` | Yes | `system`, `user`, `agent`, `llm`, `tool`. |
| `to` | `string` | Yes | `user`, `agent`, `llm`, `tool`, `client`. |
| `type` | `string` | Yes | `text`, `imageUrl`, `dispatch`, `contentList`, `functionCall`, `toolCalls`, `toolReturn`, `taskStatus`, `reasoning`, `reasoningContent`, `planning`. |
| `content` | `any` | Yes | Content payload, shape depends on `type`. |
| `reasoningContent` | `string` | No | Model reasoning text. |
| `completions` | `object` | No | Token usage info. |
| `createTime` | `string` | Yes | ISO timestamp. |

When `type` is `taskStatus`, `content` contains:

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `status` | `string` | Yes | Current task status. |
| `taskId` | `string` | No | Task ID associated with the status update. |
| `description` | `object` | No | Additional status details. |

`completions` fields:

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `usage` | `object` | Yes | Token usage. |
| `usage.promptTokens` | `number` | Yes | Prompt tokens. |
| `usage.completionTokens` | `number` | Yes | Completion tokens. |
| `usage.totalTokens` | `number` | Yes | Total tokens. |
| `usage.contextUsageRatio` | `number` | No | Context window usage ratio (0-1). |
| `id` | `string` | Yes | Model message ID. |
| `model` | `string` | Yes | Model name. |
| `limits` | `object` | No | Model limits info. |
| `limits.maxTokens` | `number` | Yes | Max output tokens limit. |
| `limits.contextWindowSize` | `number` | No | Model context window size. |

#### AgentMessageChunk

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `sessionId` | `string` | Yes | Session ID. |
| `parentTaskId` | `string` | No | Parent task ID. |
| `taskId` | `string` | Yes | Task ID. |
| `role` | `string` | Yes | `system`, `user`, `agent`, `llm`, `tool`. |
| `to` | `string` | Yes | `user`, `agent`, `llm`, `tool`, `client`. |
| `type` | `string` | Yes | `text`, `imageUrl`, `dispatch`, `contentList`, `functionCall`, `toolCalls`, `toolReturn`, `taskStatus`, `reasoning`, `reasoningContent`, `planning`. |
| `part` | `any` | Yes | Partial payload, shape depends on `type`. |
| `createTime` | `string` | Yes | ISO timestamp. |

### Endpoints

#### GET /agentkit/version

Response: `200 OK`

```
{"version":"<string>"}
```

#### POST /agentkit/initSession

Request body: `Capability`

Notes:
- `Capability.skills` is supported and forwarded as-is to LiteAgent SDK. Each item should be a complete Agent Skills markdown document.
- The source spec for each skill document is [agentskills.io/specification](https://agentskills.io/specification), especially the `SKILL.md` format with YAML frontmatter followed by Markdown content.
- `Capability.llmConfig.modelId` is also supported. AgentKit resolves `modelId` from the internal model registry (use the `id` returned by `GET /modelkit/models`), then expands it into a concrete LiteAgent `llmConfig`. The resolved model name is written to `llmConfig.model`; the gateway also fills fields such as `baseUrl`, `apiKey`, `provider`, `adapter`, and `contextWindowSize` when available.
- The gateway uses `callbackOpenTool.timeout` for external function-call waits. If omitted or invalid, it uses the 300-second compatibility default.

Response: `200 OK` (`Session`)

Example request:

Using direct LiteAgent-compatible fields:

```json
{
  "systemPrompt": "You are a helpful planner.",
  "llmConfig": {
    "baseUrl": "http://127.0.0.1:52010",
    "apiKey": "",
    "model": "qwen3-8b"
  }
}
```

Using `modelId` lookup:

```json
{
  "systemPrompt": "You are a helpful planner.",
  "llmConfig": {
    "modelId": "qwen3-8b"
  }
}
```

Example response:

```json
{"sessionId":"session-1"}
```

#### POST /agentkit/initSimple

Request body: `SimpleCapability`

Notes:
- `SimpleCapability.skills` is supported and forwarded as-is to LiteAgent SDK. Each item should be a complete Agent Skills markdown document.
- The source spec for each skill document is [agentskills.io/specification](https://agentskills.io/specification), especially the `SKILL.md` format with YAML frontmatter followed by Markdown content.
- `SimpleCapability.llmConfig.modelId` is also supported and follows the same resolution behavior as `/agentkit/initSession`.

Response: `200 OK` (`Session`)

#### POST /agentkit/chat

Query:

| Field | Type | Required |
| --- | --- | --- |
| `sessionId` | `string` | Yes |

Request body: `UserTask`.

`llmConfig` is optional. When supplied, it overrides the session's default LLM
configuration for this request only; it does not modify the session. For a
direct override, pass the complete LiteAgent-compatible configuration rather
than only the fields being changed. AgentKit also accepts the gateway-only
`llmConfig.modelId` field and resolves it through the internal model registry.

The request-level `llmConfig` fields are:

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `llmConfig.modelId` | `string` | No | AgentKit-only model registry ID. When provided, AgentKit resolves it to a concrete model configuration and fills `baseUrl`, `model`, `apiKey`, `provider`, `adapter`, and `contextWindowSize` when available. It can be used instead of the direct `baseUrl`/`model` fields; request-level tuning fields can still be supplied. |
| `llmConfig.provider` | `string` | No | `openai` or `lite_oneapi`. |
| `llmConfig.baseUrl` | `string` | Yes | LLM provider API endpoint. |
| `llmConfig.apiKey` | `string` | Yes | LLM provider API key. |
| `llmConfig.model` | `string` | Yes | Model name for this request. |
| `llmConfig.adapter` | `string` | No | Upstream protocol/provider adapter used with `provider=lite_oneapi`. |
| `llmConfig.temperature` | `number` | No | Sampling temperature; LiteAgent default is `0`. |
| `llmConfig.maxTokens` | `number` | No | Maximum token count; LiteAgent default is `4096`. |
| `llmConfig.contextWindowSize` | `number` | No | Context window size. |
| `llmConfig.topP` | `number` | No | Top-p sampling value; LiteAgent default is `1`. |
| `llmConfig.supportsToolCall` | `boolean` | No | Whether the model supports tool calling; LiteAgent default is `true`. |
| `llmConfig.supportsReasoning` | `boolean` | No | Whether the model supports reasoning; LiteAgent default is `false`. |

Response: `200 OK`, `text/event-stream`

Events:
- `message`: `AgentMessage`
- `chunk`: `AgentMessageChunk`
- `functionCall`: `{"sessionId":"<string>","functionCall":FunctionCall}`. For a
  stream-capable function call, the gateway also includes `"stream":true`.

Example request:

```json
{
  "content": [
    {"type": "text", "message": "Summarize this repository."}
  ],
  "isChunk": true,
  "llmConfig": {
    "provider": "lite_oneapi",
    "baseUrl": "https://your-oneapi-server/v1",
    "apiKey": "sk-xxxxxxxxxx",
    "model": "qwen-plus",
    "adapter": "qwen"
  }
}
```

#### POST /agentkit/chat/simple

Query:

| Field | Type | Required |
| --- | --- | --- |
| `sessionId` | `string` | Yes |

Request body: `UserTask`.

`llmConfig` has the same request-only override semantics as `/agentkit/chat`:
it overrides the session's default for this request and does not update the
session. Pass the complete configuration for a direct override. AgentKit's
gateway-only `llmConfig.modelId` lookup is also supported.

The request-level `llmConfig` fields are the same as `/agentkit/chat`:
`modelId`, `provider`, `baseUrl`, `apiKey`, `model`, `adapter`, `temperature`,
`maxTokens`, `contextWindowSize`, `topP`, `supportsToolCall`, and
`supportsReasoning`.

Example request:

```json
{
  "content": [
    {"type": "text", "message": "Give me a random number."}
  ],
  "llmConfig": {
    "provider": "lite_oneapi",
    "baseUrl": "https://your-oneapi-server/v1",
    "apiKey": "sk-xxxxxxxxxx",
    "model": "qwen-plus",
    "adapter": "qwen"
  }
}
```

Response: `200 OK` (`AgentMessage`)

Example response:

```json
{
  "sessionId": "session-1",
  "taskId": "task-1",
  "role": "llm",
  "to": "user",
  "type": "text",
  "content": "This repository provides a unified API gateway for local AI services.",
  "createTime": "2026-04-08T10:00:02.000Z"
}
```

#### GET /agentkit/history

Query:

| Field | Type | Required |
| --- | --- | --- |
| `sessionId` | `string` | Yes |
| `page` | `integer` | No |
| `pageSize` | `integer` | No |

`page` and `pageSize` must be supplied together as positive integers. Page
numbers are 1-based. When both are omitted, the complete persisted history is
returned.

Response: `200 OK` (`AgentMessage[]`)

Example response:

```json
[
  {
    "sessionId": "session-1",
    "originalTaskId": "task-1",
    "taskId": "task-1",
    "role": "user",
    "to": "agent",
    "type": "contentList",
    "content": [
      {"type": "text", "message": "Summarize this repository."}
    ],
    "createTime": "2026-04-08T10:00:00.000Z"
  }
]
```

#### GET /agentkit/history/summary

Returns one lightweight task-turn summary per item for summary-first history
loading. `page` defaults to `1`, `pageSize` defaults to `30`, and `pageSize`
must not exceed `200`.

Query:

| Field | Type | Required |
| --- | --- | --- |
| `sessionId` | `string` | Yes |
| `page` | `integer` | No |
| `pageSize` | `integer` | No |

Response: `200 OK` (`HistoryTurnSummaryDto[]`)

#### GET /agentkit/history/process

Lazily returns process messages for one task turn. `page` defaults to `1`,
`pageSize` defaults to `50`, and `pageSize` must not exceed `200`.

Query:

| Field | Type | Required |
| --- | --- | --- |
| `sessionId` | `string` | Yes |
| `originalTaskId` | `string` | Yes |
| `page` | `integer` | No |
| `pageSize` | `integer` | No |

Response: `200 OK` (`AgentMessage[]`)

#### GET /agentkit/stop

Query:

| Field | Type | Required |
| --- | --- | --- |
| `sessionId` | `string` | Yes |
| `taskId` | `string` | No |

Response: `200 OK`

```json
{"status":"ok"}
```

#### GET /agentkit/clear

Query:

| Field | Type | Required |
| --- | --- | --- |
| `sessionId` | `string` | Yes |

Response: `200 OK`

```json
{"status":"ok"}
```

#### POST /agentkit/callback

Query:

| Field | Type | Required |
| --- | --- | --- |
| `sessionId` | `string` | Yes |

Request body: `ToolReturn`

Response: `200 OK`

```json
{"status":"ok"}
```

Notes:
- If there is a pending external `functionCall` for the same `sessionId` + `toolReturn.id`, this endpoint completes that pending call.
- A late callback for a gateway-proxied call that already expired or completed returns `200 OK` with `{"status":"ignored","reason":"callback_expired"}` or `callback_completed`, and is not forwarded downstream.
- Otherwise, the request is forwarded to LiteAgent `/callback` (legacy behavior).

Example request:

```json
{
  "id": "call-1",
  "result": {
    "ok": true,
    "content": "Tool execution finished."
  }
}
```

#### POST /agentkit/streamCallback

Query:

| Field | Type | Required |
| --- | --- | --- |
| `sessionId` | `string` | Yes |

Request body: `EventToolReturn`

Response: `200 OK`

```json
{"status":"ok"}
```

Example request:

```json
{
  "event": "functionCall",
  "toolReturn": {
    "id": "call-1",
    "result": {
      "ok": true,
      "content": "Tool execution finished."
    }
  }
}
```

Notes:
- This endpoint is the stream-oriented callback companion to `/agentkit/callback`.
- It is typically used when the client keeps event context and wants to return a tool result tagged with the original stream event type.
- Late stream events for expired or completed gateway-proxied calls use the same `200 OK` ignored response and are not forwarded downstream.

### LiteAgent compatibility boundary

AgentKit exposes the LiteAgent-compatible endpoints listed above. LiteAgent's
server-only `/presetOpenSpecList` and `/session/subscribe` endpoints are not
currently proxied under `/agentkit`; configure those against LiteAgent itself
when needed.

## CronKit

CronKit exposes kernel-backed cron task management and history APIs.
All routes in this section require a Bearer token from `POST /appkit/register`.

### Schemas

#### CronContent

Same shape as `Content`.

#### AgentCronSpec

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `systemPrompt` | `string` | Yes | System prompt used by the scheduled agent. |
| `content` | `CronContent[]` | Yes | Non-empty content list for the scheduled execution input. |
| `timeoutSeconds` | `number` | No | Execution timeout in seconds. Default `3600`. |

#### CronTask

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `cronId` | `string` | Yes | Cron task ID. |
| `name` | `string` | Yes | Task name. |
| `schedule` | `string` | Yes | Cron expression. |
| `source` | `string` | Yes | Internal source/ownership marker. |
| `sessionId` | `string` | No | Optional LiteAgent session ID to reuse for scheduled runs. |
| `timezone` | `string` | No | Optional IANA task timezone. The scheduler calculates local times in this zone and serializes scheduling timestamps in UTC. |
| `enabled` | `boolean` | Yes | Whether the task is enabled. |
| `status` | `string` | Yes | Current task status. |
| `concurrency` | `string` | Yes | Concurrency policy. |
| `createdAt` | `string` | Yes | ISO timestamp. |
| `updatedAt` | `string` | Yes | ISO timestamp. |
| `lastRunAt` | `string` | No | ISO timestamp of the last run. |
| `nextRunAt` | `string` | No | ISO timestamp of the next scheduled run. |
| `spec` | `AgentCronSpec` | Yes | Scheduled agent spec. |

#### CronTaskListItem

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `cronId` | `string` | Yes | Cron task ID. |
| `name` | `string` | Yes | Task name. |
| `schedule` | `string` | Yes | Cron expression. |
| `enabled` | `boolean` | Yes | Whether the task is enabled. |
| `status` | `string` | Yes | Current task status. |
| `lastRunAt` | `string` | No | ISO timestamp of the last run. |
| `nextRunAt` | `string` | No | ISO timestamp of the next scheduled run. |

#### CronRun

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `runId` | `string` | Yes | Run ID. |
| `cronId` | `string` | Yes | Cron task ID. |
| `status` | `string` | Yes | Run status. |
| `scheduledAt` | `string` | Yes | ISO timestamp of the scheduled execution time. |
| `startedAt` | `string` | Yes | ISO timestamp of the actual start time. |
| `finishedAt` | `string` | No | ISO timestamp of completion. |
| `liteAgentSessionId` | `string` | No | LiteAgent session ID, if available. |
| `error` | `string` | No | Error message if execution failed. |
| `result` | `object` | No | Final execution result payload. |

#### CronRunListItem

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `runId` | `string` | Yes | Run ID. |
| `cronId` | `string` | Yes | Cron task ID. |
| `status` | `string` | Yes | Run status. |
| `scheduledAt` | `string` | Yes | ISO timestamp of the scheduled execution time. |
| `startedAt` | `string` | Yes | ISO timestamp of the actual start time. |
| `finishedAt` | `string` | No | ISO timestamp of completion. |

#### CronRunMessage

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `messageId` | `string` | Yes | Persisted message ID. |
| `runId` | `string` | Yes | Run ID. |
| `cronId` | `string` | Yes | Cron task ID. |
| `timestamp` | `string` | Yes | ISO timestamp when the message was persisted. |
| `message` | `AgentMessage` | Yes | Persisted message payload. |

### Endpoints

#### GET /cronkit/task

Query:

| Field | Type | Required |
| --- | --- | --- |
| `cronId` | `string` | Yes |

Response: `200 OK` (`CronTask`)

#### GET /cronkit/task/list

Query:

| Field | Type | Required |
| --- | --- | --- |
| `enabled` | `boolean` | No |
| `offset` | `number` | No |
| `limit` | `number` | No |

Response: `200 OK` (`CronTaskListItem[]`)

#### POST /cronkit/task/create

Request body:

```json
{
  "name": "Daily Summary",
  "schedule": "0 9 * * *",
  "spec": {
    "systemPrompt": "You are a scheduled agent.",
    "content": [
      {"type": "text", "message": "Generate today's summary."}
    ],
    "timeoutSeconds": 3600
  },
  "timezone": "Asia/Shanghai",
  "concurrency": "skipIfRunning",
  "enabled": true
}
```

Response: `200 OK` (`CronTask`)

Notes:
- Ownership is derived from the bearer token, not from a client-supplied `source`.
- All CronKit task and run operations are shared within the same effective `appGroupId`.

Example response:

```json
{
  "cronId": "cron-1",
  "name": "Daily Summary",
  "schedule": "0 9 * * *",
  "source": "appkit|owner=com.demo.app|group=com.demo",
  "timezone": "Asia/Shanghai",
  "enabled": true,
  "status": "active",
  "concurrency": "skipIfRunning",
  "createdAt": "2026-04-08T09:00:00.000Z",
  "updatedAt": "2026-04-08T09:00:00.000Z",
  "nextRunAt": "2026-04-09T09:00:00.000Z",
  "spec": {
    "systemPrompt": "You are a scheduled agent.",
    "content": [
      {"type": "text", "message": "Generate today's summary."}
    ],
    "timeoutSeconds": 3600
  }
}
```

#### POST /cronkit/task/update

Request body: partial `CronTask` update payload with required `cronId`.
`spec`, when provided, must use the same `AgentCronSpec` shape as creation.

Response: `200 OK` (`CronTask`)

Example request:

```json
{
  "cronId": "cron-1",
  "enabled": false
}
```

#### POST /cronkit/task/delete

Request body:

```json
{"cronId":"<string>"}
```

Response: `200 OK`

```json
{"deleted":true,"cronId":"<string>"}
```

#### POST /cronkit/task/setEnabled

Request body:

```json
{"cronId":"<string>","enabled":true}
```

Response: `200 OK` (`CronTask`)

#### POST /cronkit/task/runNow

Request body:

```json
{"cronId":"<string>","scheduledAt":"2026-03-17T09:00:00Z"}
```

Response: `200 OK` (`CronRun`)

Example response:

```json
{
  "runId": "run-1",
  "cronId": "cron-1",
  "trigger": "manual",
  "status": "succeeded",
  "scheduledAt": "2026-03-17T09:00:00.000Z",
  "startedAt": "2026-03-17T09:00:01.000Z",
  "finishedAt": "2026-03-17T09:00:30.000Z",
  "hasDisplayableResult": false,
  "result": {
    "message": "ok"
  }
}
```

#### GET /cronkit/run

Query:

| Field | Type | Required |
| --- | --- | --- |
| `runId` | `string` | Yes |

Response: `200 OK` (`CronRun`)

Notes:
- `trigger` indicates how the run was started (for example, `manual` or `scheduler`).

#### GET /cronkit/run/list

Query:

| Field | Type | Required |
| --- | --- | --- |
| `cronId` | `string` | No |
| `after` | `string` | No |
| `before` | `string` | No |
| `offset` | `number` | No |
| `limit` | `number` | No |

Response: `200 OK` (`CronRunListItem[]`)

Example response:

```json
[
  {
    "runId": "run-1",
    "cronId": "cron-1",
    "trigger": "manual",
    "status": "succeeded",
    "scheduledAt": "2026-03-17T09:00:00.000Z",
    "startedAt": "2026-03-17T09:00:01.000Z",
    "finishedAt": "2026-03-17T09:00:30.000Z",
    "hasDisplayableResult": false
  }
]
```

#### GET /cronkit/run/messages

Query:

| Field | Type | Required |
| --- | --- | --- |
| `runId` | `string` | Yes |
| `offset` | `number` | No |
| `limit` | `number` | No |

Response: `200 OK` (`CronRunMessage[]`)

Notes:
- This endpoint returns persisted `AgentMessage` records only.
- CronKit does not expose SSE or subscribe-based run streaming.

Example response:

```json
[
  {
    "messageId": "msg-1",
    "runId": "run-1",
    "cronId": "cron-1",
    "timestamp": "2026-03-17T09:00:02.000Z",
    "message": {
      "sessionId": "session-1",
      "taskId": "task-1",
      "role": "llm",
      "to": "user",
      "type": "text",
      "content": "Today's summary is ready.",
      "createTime": "2026-03-17T09:00:02.000Z"
    }
  }
]
```

If kernel cron is unavailable, CronKit may return `503`.

## RagKit

RagKit exposes kernel-backed RAG base, document, sync, and query APIs.
All routes in this section require a Bearer token from `POST /appkit/register`.

Authorization model:
- Base/document write operations require the owner `bundleId`
- Base/document reads and query are shared within the same `appGroupId`

### Schemas

#### RagBase

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `id` | `string` | Yes | RAG base ID. |
| `name` | `string` | Yes | Base name. |
| `docsName` | `string` | Yes | Embeddings docs collection name. |
| `docsId` | `string` | Yes | Embeddings docs collection ID. May be empty before embeddings are ready. |
| `metadata` | `object` | No | User metadata plus system ownership metadata. |
| `createdAt` | `string` | Yes | ISO timestamp. |
| `updatedAt` | `string` | Yes | ISO timestamp. |

Ownership fields stored in `metadata`:

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `ownerBundleId` | `string` | Yes | Bundle allowed to modify this base. |
| `ownerAppGroupId` | `string` | Yes | App group allowed to read/query this base. |

#### RagBaseListItem

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `id` | `string` | Yes | RAG base ID. |
| `name` | `string` | Yes | Base name. |
| `createdAt` | `string` | Yes | ISO timestamp. |
| `updatedAt` | `string` | Yes | ISO timestamp. |

#### RagDocument

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `id` | `string` | Yes | Base-scoped document ID. |
| `baseId` | `string` | Yes | Parent base ID. |
| `title` | `string` | Yes | Document title. |
| `markdown` | `string` | Yes | Full markdown body. |
| `contentHash` | `string` | Yes | Stable normalized content hash. |
| `metadata` | `object` | No | User metadata. |
| `createdAt` | `string` | Yes | ISO timestamp. |
| `updatedAt` | `string` | Yes | ISO timestamp. |
| `indexedAt` | `string` | No | ISO timestamp of last successful sync. |
| `syncStatus` | `string` | Yes | `pending`, `synced`, or `failed`. |

#### RagDocumentListItem

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `id` | `string` | Yes | Base-scoped document ID. |
| `baseId` | `string` | Yes | Parent base ID. |
| `title` | `string` | Yes | Document title. |
| `updatedAt` | `string` | Yes | ISO timestamp. |
| `indexedAt` | `string` | No | ISO timestamp of last successful sync. |
| `syncStatus` | `string` | Yes | `pending`, `synced`, or `failed`. |

#### RagMarkdownDocumentInput

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `documentId` | `string` | Yes | Base-scoped document ID. |
| `title` | `string` | Yes | Document title. |
| `markdown` | `string` | Yes | Full markdown body. |
| `metadata` | `object` | No | User metadata. |

#### RagDocumentSyncResult

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `baseId` | `string` | Yes | Base ID. |
| `documentId` | `string` | Yes | Document ID. |
| `syncStatus` | `string` | Yes | `pending`, `synced`, or `failed`. |
| `keptCount` | `number` | Yes | Unchanged segment count. |
| `updatedCount` | `number` | Yes | Updated segment count. |
| `insertedCount` | `number` | Yes | Inserted segment count. |
| `deletedCount` | `number` | Yes | Deleted segment count. |
| `syncedAt` | `string` | Yes | ISO timestamp for this sync attempt. |

#### RagBatchItemResult

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `baseId` | `string` | Yes | Base ID. |
| `documentId` | `string` | Yes | Document ID. |
| `status` | `string` | Yes | `success`, `failed`, or `skipped`. |
| `syncStatus` | `string` | Yes | `pending`, `synced`, or `failed`. |
| `message` | `string` | No | Optional failure or skip message. |

#### RagBatchResult

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `totalCount` | `number` | Yes | Total processed item count. |
| `successCount` | `number` | Yes | Success item count. |
| `failedCount` | `number` | Yes | Failed item count. |
| `skippedCount` | `number` | Yes | Skipped item count. |
| `processedAt` | `string` | Yes | ISO timestamp. |
| `items` | `RagBatchItemResult[]` | Yes | Per-document results. |

#### RagQueryResult

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `baseId` | `string` | Yes | Base ID. |
| `query` | `string` | Yes | Original query text. |
| `hits` | `RagDocumentHit[]` | Yes | Aggregated document hits. |

#### RagDocumentHit

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `documentId` | `string` | Yes | Document ID. |
| `title` | `string` | Yes | Document title. |
| `score` | `number` | Yes | Aggregated score. |
| `snippet` | `string` | Yes | Top matching snippet. |
| `segments` | `RagSegmentHit[]` | Yes | Matching segments. |

#### RagSegmentHit

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `segmentId` | `string` | Yes | Segment ID. |
| `score` | `number` | Yes | Segment score. |
| `text` | `string` | Yes | Segment text. |
| `headingPath` | `string` | Yes | Markdown heading path. |

### Endpoints

#### GET /ragkit/base

Query:

| Field | Type | Required |
| --- | --- | --- |
| `baseId` | `string` | Yes |

Response: `200 OK` (`RagBase`)

#### GET /ragkit/base/list

Query:

| Field | Type | Required |
| --- | --- | --- |
| `offset` | `number` | No |
| `limit` | `number` | No |

Response: `200 OK` (`RagBaseListItem[]`)

Notes:
- Returns only bases visible to the current token's effective `appGroupId`.

#### POST /ragkit/base/create

Request body:

```json
{
  "baseId": "product-docs",
  "name": "Product Docs",
  "metadata": {
    "domain": "docs",
    "language": "en"
  }
}
```

Response: `200 OK` (`RagBase`)

Notes:
- Ownership metadata is injected by the gateway. Client-supplied
  `ownerBundleId` / `ownerAppGroupId` values are overwritten.

#### POST /ragkit/base/update

Request body:

```json
{
  "baseId": "product-docs",
  "name": "Product Docs v2",
  "metadata": {
    "language": "en"
  }
}
```

Response: `200 OK` (`RagBase`)

#### POST /ragkit/base/delete

Request body:

```json
{"baseId":"product-docs"}
```

Response: `200 OK`

```json
{"deleted":true,"baseId":"product-docs"}
```

#### GET /ragkit/document

Query:

| Field | Type | Required |
| --- | --- | --- |
| `baseId` | `string` | Yes |
| `documentId` | `string` | Yes |

Response: `200 OK` (`RagDocument`)

#### GET /ragkit/document/list

Query:

| Field | Type | Required |
| --- | --- | --- |
| `baseId` | `string` | Yes |
| `offset` | `number` | No |
| `limit` | `number` | No |

Response: `200 OK` (`RagDocumentListItem[]`)

#### POST /ragkit/document/upsert

Request body:

```json
{
  "baseId": "product-docs",
  "documentId": "intro",
  "title": "Introduction",
  "markdown": "# Intro\n\nHello world",
  "metadata": {
    "source": "manual"
  },
  "sync": true
}
```

Response: `200 OK` (`RagDocument`)

Notes:
- `sync=false` stores the document locally without forcing immediate embeddings sync.

#### POST /ragkit/document/upsertBatch

Request body:

```json
{
  "baseId": "product-docs",
  "sync": false,
  "documents": [
    {
      "documentId": "intro",
      "title": "Introduction",
      "markdown": "# Intro\n\nHello world"
    },
    {
      "documentId": "faq",
      "title": "FAQ",
      "markdown": "# FAQ\n\nCommon questions"
    }
  ]
}
```

Response: `200 OK` (`RagBatchResult`)

#### POST /ragkit/document/delete

Request body:

```json
{"baseId":"product-docs","documentId":"intro"}
```

Response: `200 OK`

```json
{"deleted":true,"baseId":"product-docs","documentId":"intro"}
```

#### POST /ragkit/sync/document

Request body:

```json
{"baseId":"product-docs","documentId":"intro"}
```

Response: `200 OK` (`RagDocumentSyncResult`)

#### POST /ragkit/sync/base

Request body:

```json
{"baseId":"product-docs"}
```

Response: `200 OK` (`RagBatchResult`)

#### POST /ragkit/sync/retryFailed

Request body:

```json
{"baseId":"product-docs"}
```

Response: `200 OK` (`RagBatchResult`)

Notes:
- If `baseId` is omitted or empty, the gateway retries failed documents across
  all bases visible to the current token's `appGroupId`.
- Writes are still restricted to owner `bundleId` on a per-base basis.

#### POST /ragkit/query

Request body:

```json
{
  "baseId": "product-docs",
  "query": "How do I ingest markdown?",
  "limit": 5,
  "candidateLimit": 20
}
```

Response: `200 OK` (`RagQueryResult`)

Example:

```json
{
  "baseId": "product-docs",
  "query": "How do I ingest markdown?",
  "hits": [
    {
      "documentId": "intro",
      "title": "Introduction",
      "score": 0.91,
      "snippet": "RAG documents are ingested from markdown text.",
      "segments": [
        {
          "segmentId": "seg-1",
          "score": 0.91,
          "text": "RAG documents are ingested from markdown text.",
          "headingPath": "Intro"
        }
      ]
    }
  ]
}
```

## AppKit

### POST /appkit/register

Request body:

```
{"bundleId":"com.demo.app","appGroupId":"com.demo"}
```

Response: `200 OK`

```
{"token":"sk-...","bundleId":"com.demo.app","appGroupId":"com.demo"}
```

Example request without explicit `appGroupId`:

```json
{"bundleId":"com.demo.app"}
```

Example response:

```json
{"token":"sk-...","bundleId":"com.demo.app","appGroupId":"com.demo.app"}
```

Notes:
- `appGroupId` is optional.
- If omitted, the server uses `bundleId` as the effective group ID.

An app may also declare local OpenTool server dependencies by stable `ref`
and server `name`:

```json
{
  "bundleId": "com.demo.app",
  "opentoolServers": [
    {"ref": "websearch", "name": "opentool-server-websearch"}
  ]
}
```

Registration always selects the highest semantic version installed for the
name. Apps cannot pin a specific server version. If none of the matching
versions are semantic versions, daemon list order is retained as the fallback.

This integration requires OpenTool daemon API v2 with the
`artifactRegistryV2` and `startToolTerminalV1` capabilities (daemon 0.5.0 or
newer). Older daemon contracts are rejected before Server or Tool payloads are
read.

The gateway checks the local OpenTool daemon before returning. A ready tool
returns its callable `id`; a tool being launched and a missing local server do
not return an `id`:

```json
{
  "token": "sk-...",
  "bundleId": "com.demo.app",
  "appGroupId": "com.demo.app",
  "opentoolServers": [
    {
      "ref": "websearch",
      "server": {
        "namespace": "local",
        "repo": "local",
        "name": "opentool-server-websearch",
        "version": "1.2.0",
        "tag": "1.2.0"
      },
      "status": "running",
      "id": "tool-..."
    }
  ]
}
```

Possible registration statuses are `running`, `starting`, and `notFound`.
`id` is present only for `running`. Starting continues asynchronously; its
eventual success or failure is delivered by `GET /appkit/subscribe`.

OpenTool V2 clients should use `namespace` and `version`. AppKit also emits the
deprecated aliases `repo` and `tag` with identical values in registration and
subscription event `server` objects so already-distributed legacy SDK clients
remain compatible. The aliases are an AppKit response compatibility layer;
the daemon contract remains V2-only.

### GET /appkit/subscribe

Requires Bearer token (token from `/appkit/register`).

Optional ToolKit lifecycle notifications can be selected on the subscription:

```http
GET /appkit/subscribe?toolEvents=all
GET /appkit/subscribe?toolEvents=selected&toolIds=tool-a,tool-b
```

`toolEvents=all` watches every OpenTool daemon and App-owned ToolKit entry
visible to ToolKit. `toolEvents=selected` watches only the comma-separated IDs
in `toolIds` (repeated `toolId` query parameters are also accepted). If omitted,
the stream keeps its existing app-targeted events and does not watch the global
tool catalog. The selection is bound to this SSE connection; clients should
subscribe again after reconnecting. Global availability events are not queued
while disconnected.

The server checks the catalog every five seconds while at least one filtered
subscription is connected and emits transitions as `appEvent`s with
`source: "toolkit"` and type `toolkit.tool.available` or
`toolkit.tool.unavailable`. Their `subject` is the ToolKit ID; `data` contains
the tool descriptor, current `status`, and a `reason` such as `registered`,
`recovered`, `stopped`, or `removed`. Apps can call `GET /toolkit/list` after
connecting to initialize their current view, then use these events to refresh
the catalog without receiving every ToolKit entry on every event.

Response: `200 OK`, `text/event-stream`.

Event examples:

```
event: welcome
data: {"bundleId":"com.demo.app"}

```

New business notifications use the generic `appEvent` envelope. When ToolKit
finishes provisioning a local OpenTool server that returned `starting`, it
emits the ready tool ID:

```text
id: evt-...
event: appEvent
data: {"version":1,"id":"evt-...","type":"toolkit.provision.succeeded","source":"toolkit","time":"2026-07-15T10:30:00.000Z","subject":"websearch","data":{"ref":"websearch","name":"opentool-server-websearch","status":"running","server":{"namespace":"local","name":"opentool-server-websearch","version":"1.2.0"},"id":"tool-..."}}

```

If provisioning fails instead, it emits:

```text
id: evt-...
event: appEvent
data: {"version":1,"id":"evt-...","type":"toolkit.provision.failed","source":"toolkit","time":"2026-07-15T10:30:00.000Z","subject":"websearch","data":{"ref":"websearch","name":"opentool-server-websearch","status":"failed","server":{"namespace":"local","name":"opentool-server-websearch","version":"1.2.0"},"error":{"code":"startFailed","message":"..."}}}

```

After a declared tool becomes ready, AgentOS monitors both the OpenTool daemon
and the concrete tool process. If either becomes unavailable, it emits:

```text
id: evt-...
event: appEvent
data: {"version":1,"id":"evt-...","type":"toolkit.tool.unavailable","source":"toolkit","time":"2026-07-15T10:35:00.000Z","subject":"websearch","data":{"ref":"websearch","name":"opentool-server-websearch","id":"tool-...","status":"unavailable","scope":"tool","reason":"healthcheckFailed","server":{"namespace":"local","name":"opentool-server-websearch","version":"1.2.0"}}}

```

`scope` is `daemon` when the daemon stopped, errored, or could not be reached;
otherwise it is `tool`. Tool reasons include `removed`, `stopped`, and
`healthcheckFailed`. Daemon reasons include `daemonStarting`, `daemonStopped`,
`daemonError`, and `daemonUnavailable`.

When the same tool is healthy again, AgentOS emits the symmetric transition:

```text
id: evt-...
event: appEvent
data: {"version":1,"id":"evt-...","type":"toolkit.tool.available","source":"toolkit","time":"2026-07-15T10:35:05.000Z","subject":"websearch","data":{"ref":"websearch","name":"opentool-server-websearch","id":"tool-...","status":"running","scope":"tool","reason":"recovered","server":{"namespace":"local","name":"opentool-server-websearch","version":"1.2.0"}}}

```

Availability events are transition-based: repeated checks in the same state do
not emit duplicates. The `id` identifies the concrete OpenTool instance that
was returned by registration or `toolkit.provision.succeeded`.

If the app has not subscribed yet, AppKit events are queued and sent immediately
after `welcome`. Apps should treat `toolkit.provision.succeeded` as the point at
which a declaration that returned `starting` becomes callable, and stop using a
tool after `toolkit.tool.unavailable` until `toolkit.tool.available` arrives.
The `app.command.requested` type is reserved for future commands sent to apps.

When the user activates (clicks) a notification that an App published through
NotifyKit in the AgentOS Desktop shell, the shell launches or focuses the App
and then emits `notification.activated` on that App's AppKit channel:

```text
id: evt-...
event: appEvent
data: {"version":1,"id":"evt-...","type":"notification.activated","source":"notifykit","time":"2026-07-15T10:40:00.000Z","subject":"job-123","data":{"notificationId":"ntf-...","eventType":"task.completed","subjectId":"job-123"}}

```

`subject` is the `subjectId` the App supplied to NotifyKit, or the notification
id when none was supplied. The shell never interprets `subjectId`; the App
decides how to navigate to it. Because AppKit queues events for an App that has
not subscribed yet, an App that was not running when the user clicked still
receives the event right after `welcome`.

If the token is missing or invalid, returns `401`.

## NotifyKit

NotifyKit lets an App submit a user-facing event to the AgentOS notification
center. It is intentionally content-only: the App cannot provide a priority,
group ID, deduplication key, or presentation policy.

### POST /notifykit/notifications

Requires the Bearer token returned by `POST /appkit/register`.

Request body:

```json
{
  "eventType": "task.completed",
  "subjectId": "job-123",
  "title": "Task complete",
  "message": "The export is ready."
}
```

`eventType` is a lowercase dotted name. The platform derives the category and
level only for platform-defined event names, limits each App's event rate, bounds the number of visible
categories, and deduplicates repeated events. Known categories include
`auth`, `chat`, `download`, `model`, `service`, `sync`, `task`, `transfer`, and
`update`; unknown or overflow categories are grouped as `other`.

Repeated events with the same `subjectId` are collapsed into one item. Events
without a subject are collapsed when their content repeats within the short
deduplication window. The response contains the platform-owned notification
record and its aggregate count. `429` means the App source exceeded its rate
limit.

AgentOS Desktop forwards NotifyKit notifications to the native macOS /
Windows notification center while its window is not in the foreground. This is
a presentation detail owned by the shell: Apps cannot request buttons, sounds,
or persistence. Clicking a native notification opens the publishing App and
emits `notification.activated` to it (see AppKit events above).

## AuthKit

AuthKit provides OAuth-like authorization for third-party apps. It lets
external apps request user consent, exchange an authorization code for an
access token, and retrieve AgentOS user information.

All endpoints except `GET /authkit/userinfo` require an AppKit-issued bearer
token (`POST /appkit/register`). `GET /authkit/userinfo` requires an
AuthKit-issued access token obtained through the authorization flow.

### Authorization Flow

1. App calls `POST /authkit/authorize` to create an authorization request.
2. If the app was previously authorized, response is `200` with `authCode`.
   Otherwise response is `202` with `status: "pending"`.
3. For pending requests, poll `GET /authkit/authorize/<requestId>/status`
   until `status` becomes `granted` (with `authCode`), `denied`, or `timeout`.
4. Exchange the `authCode` for an access token via `POST /authkit/token`.
5. Use the access token to call `GET /authkit/userinfo`.
6. Revoke a grant with `POST /authkit/revoke`.

Pending requests expire after 3 minutes.

### Schemas

#### AuthRequestResponse

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `requestId` | `string` | Yes | Authorization request ID. |
| `status` | `string` | Yes | `pending`, `granted`, `denied`, or `timeout`. |
| `authCode` | `string` | No | Present when `status` is `granted`. |

#### TokenResponse

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `accessToken` | `string` | Yes | AuthKit access token (prefixed `akt-`). |
| `userId` | `string` | No | Stable per-app user ID (SHA-256 derived). |
| `userInfo` | `object` | Yes | User profile object. |
| `userInfo.name` | `string` | Yes | User display name. |
| `userInfo.avatarUrl` | `string` | Yes | User avatar URL (may be empty). |

#### UserInfo

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `userId` | `string` | No | Stable per-app user ID. |
| `name` | `string` | Yes | User display name. |
| `avatarUrl` | `string` | Yes | User avatar URL. |

### Endpoints

#### POST /authkit/authorize

Initiate an authorization request.

Request body:

```json
{
  "scopes": ["profile"],
  "appName": "My App"
}
```

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `scopes` | `string[]` | No | Requested scopes. Defaults to `["profile"]`. |
| `appName` | `string` | No | Display name for the requesting app. |

Response: `200 OK` (previously authorized) or `202 Accepted` (pending)

```json
{"requestId":"req-1","status":"granted","authCode":"ac-..."}
```

#### GET /authkit/authorize/\<requestId\>/status

Poll the status of a pending authorization request.

Response: `200 OK` (`AuthRequestResponse`)

```json
{"requestId":"req-1","status":"pending"}
```

Returns `404` if the request ID is not found.

#### POST /authkit/token

Exchange an authorization code for an access token.

Request body:

```json
{"authCode":"ac-..."}
```

Response: `200 OK` (`TokenResponse`)

```json
{
  "accessToken": "akt-...",
  "userId": "a1b2c3...",
  "userInfo": {
    "name": "AgentOS User",
    "avatarUrl": ""
  }
}
```

Returns `400` if the `authCode` is missing, invalid, or expired.

#### GET /authkit/userinfo

Retrieve user information using an AuthKit access token.

```http
Authorization: Bearer <akt-...>
```

Response: `200 OK` (`UserInfo`)

```json
{
  "userId": "a1b2c3...",
  "name": "AgentOS User",
  "avatarUrl": ""
}
```

Error responses:

| Status | Error Code | Description |
| --- | --- | --- |
| `401` | `invalid_token` | Token not recognized. |
| `401` | `auth_expired` | AgentOS user is not logged in. |
| `401` | `token_revoked` | Authorization has been revoked. |
| `404` | `not_found` | User not found. |

#### POST /authkit/revoke

Revoke a previously granted authorization.

Request body:

```json
{"bundleId":"com.demo.app"}
```

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `bundleId` | `string` | No | Defaults to the token's own `bundleId`. |

Response: `200 OK`

```json
{"status":"revoked"}
```

## DiscoveryKit

DiscoveryKit provides nearby AgentOS device discovery. Apps register
themselves as discoverable, query for peer devices, and subscribe to
real-time peer events via SSE.

All endpoints require an AppKit-issued bearer token.

### Schemas

#### PeerApp

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `bundleId` | `string` | No | App bundle ID. |
| `userId` | `string` | No | Stable per-app user ID from AuthKit. |
| `username` | `string` | No | User display name. |
| `appName` | `string` | No | App display name. |
| `avatarUrl` | `string` | No | User avatar URL. |

#### PeerDevice

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `deviceId` | `string` | Yes | Device fingerprint. |
| `name` | `string` | Yes | User display name on the device. |
| `avatarUrl` | `string` | No | User avatar URL. |
| `deviceName` | `string` | Yes | Device name (e.g. hostname). |
| `deviceType` | `string` | Yes | Device type identifier. |
| `host` | `string` | Yes | Device IP address. |
| `port` | `integer` | Yes | Device service port. |
| `online` | `boolean` | Yes | Whether the device is currently reachable. |
| `apps` | `PeerApp[]` | Yes | Registered apps on the device. |

### Endpoints

#### POST /discoverykit/register

Register the current app as discoverable. The gateway resolves user identity
and app name from the AuthKit grant associated with the token's `bundleId`.

Request body:

```json
{"receivePolicy":"autoAccept"}
```

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `receivePolicy` | `string` | No | `autoAccept` or `requireConfirm`. Defaults to `autoAccept`. |

Response: `200 OK`

```json
{"status":"registered","bundleId":"com.demo.app"}
```

Returns `503` if the discovery service is not available.

#### POST /discoverykit/unregister

Remove the current app from discovery broadcast.

Response: `200 OK`

```json
{"status":"unregistered","bundleId":"com.demo.app"}
```

#### GET /discoverykit/peers

List discovered peer devices. With an AppKit token, only peers running the
same `bundleId` are returned (app-level scan).

Response: `200 OK` (`PeerDevice[]`)

```json
[
  {
    "deviceId": "abc123",
    "name": "AgentOS User",
    "deviceName": "MacBook Pro",
    "deviceType": "desktop",
    "host": "192.168.1.100",
    "port": 8888,
    "online": true,
    "apps": [
      {
        "bundleId": "com.demo.app",
        "userId": "a1b2c3...",
        "username": "AgentOS User"
      }
    ]
  }
]
```

#### GET /discoverykit/peers/stream

Subscribe to real-time peer device events via SSE.

Response: `200 OK`, `text/event-stream`

Events:

```text
event: peer.joined
data: {"type":"joined","device":{...}}

event: peer.left
data: {"type":"left","device":{...}}

event: peer.updated
data: {"type":"updated","device":{...}}
```

Event types: `joined`, `left`, `updated`.

#### GET /discoverykit/self

Get the current device's own info in the same structure as a `PeerDevice`,
plus status fields.

Response: `200 OK`

```json
{
  "deviceId": "self-device-id",
  "name": "AgentOS User",
  "deviceName": "MacBook Pro",
  "deviceType": "desktop",
  "host": "192.168.1.50",
  "port": 8888,
  "online": true,
  "apps": [],
  "nearbyTransferEnabled": true,
  "registered": true
}
```

## TransferKit

TransferKit provides cross-device file transfer between AgentOS devices.
It handles sending files, tracking progress, managing receive policies,
and persisting transfer history.

All endpoints require an AppKit-issued bearer token.

### Schemas

#### TransferFileInfo

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `fileName` | `string` | Yes | File name. |
| `size` | `integer` | Yes | File size in bytes. |
| `filePath` | `string` | Yes | Absolute file path on the sending device. |
| `mimeType` | `string` | No | MIME type. |

#### TransferSession

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `transferId` | `string` | Yes | Transfer session ID. |
| `state` | `string` | Yes | `pending`, `preparing`, `transferring`, `completed`, `failed`, or `cancelled`. |
| `progress` | `number` | Yes | Overall progress 0.0–1.0. |
| `targetDeviceId` | `string` | Yes | Target device fingerprint. |
| `bundleId` | `string` | Yes | Sender app bundle ID. |
| `userId` | `string` | No | Sender user ID. |
| `targetBundleId` | `string` | No | Target app bundle ID. |
| `files` | `TransferFileInfo[]` | Yes | Files being transferred. |
| `errorMessage` | `string` | No | Error details when `state` is `failed`. |

#### IncomingTransferEvent

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `transferId` | `string` | Yes | Transfer session ID. |
| `fromDeviceId` | `string` | Yes | Sender device fingerprint. |
| `fromName` | `string` | Yes | Sender display name. |
| `sourceBundleId` | `string` | Yes | Sender app bundle ID. |
| `targetBundleId` | `string` | No | Target app bundle ID. |
| `autoAccepted` | `boolean` | Yes | Whether the transfer was auto-accepted. |
| `files` | `ReceivedFileInfo[]` | Yes | Received file details. |

#### ReceivedFileInfo

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `fileName` | `string` | Yes | File name. |
| `size` | `integer` | Yes | File size in bytes. |
| `savedPath` | `string` | Yes | Absolute path where the file was saved. |
| `mimeType` | `string` | No | MIME type. |

#### TransferHistoryRecord

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `id` | `string` | Yes | Record ID. |
| `direction` | `string` | Yes | `send` or `receive`. |
| `peerDeviceId` | `string` | Yes | Peer device fingerprint. |
| `peerName` | `string` | Yes | Peer display name. |
| `peerAvatarUrl` | `string` | No | Peer avatar URL. |
| `files` | `TransferHistoryFile[]` | Yes | Transferred files. |
| `totalSize` | `integer` | Yes | Total size in bytes. |
| `state` | `string` | Yes | Final transfer state. |
| `timestamp` | `string` | Yes | ISO timestamp. |
| `savedDir` | `string` | No | Directory where received files were saved. |

#### TransferHistoryFile

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `fileName` | `string` | Yes | File name. |
| `size` | `integer` | Yes | File size in bytes. |
| `filePath` | `string` | No | File path. |

### Endpoints

#### POST /transferkit/send

Send files to a target device. File paths are validated against the app's
sandboxed data directory.

Request body:

```json
{
  "targetDeviceId": "abc123",
  "targetBundleId": "com.demo.app",
  "files": [
    {
      "fileName": "report.pdf",
      "size": 1048576,
      "filePath": "/data/com.demo.app/files/report.pdf",
      "mimeType": "application/pdf"
    }
  ]
}
```

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `targetDeviceId` | `string` | Yes | Target device fingerprint. |
| `targetBundleId` | `string` | No | Target app bundle ID for app-level transfer. |
| `files` | `TransferFileInfo[]` | Yes | Files to send (non-empty). |

Response: `200 OK` (`TransferSession`)

```json
{
  "transferId": "tf-1",
  "state": "preparing",
  "progress": 0.0,
  "targetDeviceId": "abc123",
  "bundleId": "com.demo.app",
  "files": [
    {"fileName": "report.pdf", "size": 1048576, "filePath": "/data/com.demo.app/files/report.pdf", "mimeType": "application/pdf"}
  ]
}
```

Returns `503` if nearby transfer is not available. Returns `502` if the
target device is unreachable.

#### GET /transferkit/transfers

List active transfers for the current app.

Response: `200 OK` (`TransferSession[]`)

#### GET /transferkit/transfers/\<transferId\>/status

Get the status of a specific transfer.

Response: `200 OK` (`TransferSession`)

Returns `404` if the transfer is not found.

#### GET /transferkit/transfers/\<transferId\>/stream

Subscribe to real-time progress updates for a transfer via SSE.

Response: `200 OK`, `text/event-stream`

```text
data: {"transferId":"tf-1","state":"transferring","progress":0.5,...}

data: {"transferId":"tf-1","state":"completed","progress":1.0,...}
```

The stream closes automatically when the transfer reaches `completed` or
`failed` state. A keep-alive comment is sent every 15 seconds.

#### POST /transferkit/transfers/\<transferId\>/cancel

Cancel an in-progress transfer.

Response: `200 OK`

```json
{"status":"cancelled"}
```

Returns `400` if the transfer cannot be cancelled (already completed or
cancelled).

#### POST /transferkit/transfers/\<transferId\>/respond

Accept or decline an incoming transfer (used with `requireConfirm` policy).

Request body:

```json
{"accept": true}
```

Response: `200 OK`

```json
{"status":"accepted"}
```

Returns `404` if the transfer is not found or was already responded to.

#### GET /transferkit/receive/stream

Subscribe to incoming file transfer events via SSE. Events are filtered to
the current app's `bundleId`.

Response: `200 OK`, `text/event-stream`

```text
event: file.received
data: {"transferId":"tf-2","fromDeviceId":"def456","fromName":"Other Device","sourceBundleId":"com.demo.app","autoAccepted":true,"files":[{"fileName":"photo.jpg","size":2097152,"savedPath":"/received/photo.jpg"}]}
```

A keep-alive comment is sent every 15 seconds.

#### PUT /transferkit/receive/policy

Set the file receive policy for the current app.

Request body:

```json
{"policy":"requireConfirm"}
```

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `policy` | `string` | Yes | `autoAccept` or `requireConfirm`. |

Response: `200 OK`

```json
{"policy":"requireConfirm","bundleId":"com.demo.app"}
```

#### GET /transferkit/receive/policy

Get the current file receive policy.

Response: `200 OK`

```json
{"policy":"autoAccept","bundleId":"com.demo.app"}
```

#### GET /transferkit/history

Get transfer history records.

Query:

| Field | Type | Required |
| --- | --- | --- |
| `deviceId` | `string` | No |
| `userId` | `string` | No |

Response: `200 OK` (`TransferHistoryRecord[]`)

#### DELETE /transferkit/history/\<recordId\>

Delete a specific history record.

Query:

| Field | Type | Required |
| --- | --- | --- |
| `deviceId` | `string` | No |
| `userId` | `string` | No |

Response: `200 OK`

```json
{"status":"deleted"}
```

Returns `404` if the record is not found.

#### DELETE /transferkit/history

Clear all history records for a scope.

Query:

| Field | Type | Required |
| --- | --- | --- |
| `deviceId` | `string` | No |
| `userId` | `string` | No |

Response: `200 OK`

```json
{"status":"cleared"}
```

## Root

### GET /


Response: `200 OK`

```json
{
  "name": "AgentOS API Gateway",
  "version": "1.0.0",
  "description": "Unified API gateway for all local AI services",
  "baseUrl": "http://localhost:8888",
  "endpoints": {
    "/version": "Gateway version",
    "/ready": "Gateway readiness",
    "/agentkit/*": "AgentKit API (agent service, requires Token)",
    "/cronkit/*": "CronKit API (cron task management, requires Token)",
    "/ragkit/*": "RagKit API (RAG knowledge/query, requires Token)",
    "/appkit/*": "AppKit API (app registration/subscription)",
    "/authkit/*": "AuthKit API (OAuth-like authorization, requires Token)",
    "/discoverykit/*": "DiscoveryKit API (nearby device discovery, requires Token)",
    "/transferkit/*": "TransferKit API (cross-device file transfer, requires Token)",
    "/toolkit/*": "ToolKit API (requires Token)",
    "/modelkit/models": "Task-oriented model listing",
    "/modelkit/chat/models": "OpenAI-compatible chat model listing",
    "/modelkit/chat/*": "Chat/vision generation (Chat Completions, Responses, Messages)",
    "/modelkit/embedding/*": "Text embedding",
    "/modelkit/asr/*": "Speech-to-text",
    "/modelkit/tts/*": "Text-to-speech",
    "/modelkit/decision/*": "Decision models (typed questions, /v1/systemone)",
    "/modelkit/app-models": "App model registration API"
  }
}
```

### GET /version

Response: `200 OK`

```json
{"version":"1.0.0"}
```

### GET /ready

Response: `200 OK` or `503 Service Unavailable`

```json
{
  "ready": true,
  "llmConfigured": true,
  "llmServicesReady": true,
  "liteAgentReady": true,
  "openToolDaemonReady": true,
  "embeddingsReady": true,
  "reasons": []
}
```

## ToolKit API

ToolKit is the gateway entry point for tool runtime APIs. External clients call
`/toolkit/*` on the AgentOS API Gateway; they do not need to know or call the
internal tool runtime path. Server build/import APIs are managed by the platform
and process lifecycle APIs are not exposed as public ToolKit APIs.

ToolKit requests require the Bearer token returned by `POST /appkit/register`.

For a gateway running on the default port:

```bash
TOKEN=$(curl -s http://127.0.0.1:8888/appkit/register \
  -H 'content-type: application/json' \
  -d '{"bundleId":"com.demo.app"}' | jq -r .token)
curl http://127.0.0.1:8888/toolkit/list \
  -H "authorization: Bearer $TOKEN"
```

### Authentication

All ToolKit endpoints require:

```http
Authorization: Bearer <token returned by POST /appkit/register>
```

Missing or invalid tokens return `401`.

### Endpoint Summary

| Method | Path | Description |
| --- | --- | --- |
| GET | `/toolkit/list` | List callable tools; `all=1` also includes stopped `opentool-server` tools. |
| POST | `/toolkit/{toolId}/call` | Call a tool function. |
| POST | `/toolkit/{toolId}/streamCall` | Call a tool function with SSE results. |
| GET | `/toolkit/{toolId}/load` | Return the tool description and function schemas. |

Hosts can opt App-owned backends into ToolKit as `app:{bundleId}` tools,
independently of OpenTool Daemon. The host controls visibility, function grants,
and backend lifecycle. Desktop exposes these tools only to its authenticated
local Harness, lists them only while the backend is connected and an enabled
function is available, and does not start Apps on demand. Ordinary AppKit
tokens cannot discover or directly call these Desktop App tools. Other hosts
can choose different policies. App entries omit `host` and `port` because the
gateway proxies their calls.
For App tools, ToolKit translates its `FunctionCall` body (`id`, `name`, and
`arguments`) to the App's JSON-RPC request and adapts the JSON-RPC response and
SSE frames back to ToolKit result shapes. The App backend does not need to
implement the AgentOS `FunctionCall` wire format.

### Common Schemas

#### Tool

```json
{
  "id": "tool-1",
  "alias": "alpha",
  "host": "127.0.0.1",
  "port": 9001,
  "status": "running",
  "serverId": "srv-1",
  "server": {
    "namespace": "demo",
    "name": "demo",
    "version": "1.0.0"
  }
}
```

`status` is usually `running` or `notRunning`. `serverId` and `server` may be
omitted. When present, they identify the source server used to create the tool.

#### FunctionCall

```json
{
  "id": "call-001",
  "name": "status",
  "arguments": {
    "depth": 1
  }
}
```

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `id` | `string` | Yes | Client-generated call id. The same id is returned in `ToolReturn`. |
| `name` | `string` | Yes | Function name from `GET /toolkit/{toolId}/load`. |
| `arguments` | `object` | Yes | Function arguments matching the function parameter schema. |

#### ToolReturn

```json
{
  "id": "call-001",
  "result": {
    "ok": true
  }
}
```

#### SSE Results

`POST /toolkit/{toolId}/streamCall` returns `text/event-stream`:

```text
event:DATA
data:{"json":"payload"}
```

Possible generic event names are `START`, `DATA`, `DONE`, and `ERROR`.

### Endpoints

#### GET /toolkit/list

Query parameters:

| Name | Type | Required | Description |
| --- | --- | --- | --- |
| `all` | `0` or `1` | No | Omit or use `0` for running tools only. Use `1` to include stopped tools. |

Response:

```json
[
  {
    "id": "tool-1",
    "alias": "alpha",
    "host": "127.0.0.1",
    "port": 9001,
    "status": "running",
    "serverId": "srv-1",
    "server": {
      "namespace": "demo",
      "name": "demo",
      "version": "1.0.0"
    }
  }
]
```

#### GET /toolkit/{toolId}/load

Returns the tool OpenTool JSON description. Use this endpoint to discover the
functions, parameters, and return schemas before calling a function.

Response shape:

```json
{
  "info": {
    "title": "Demo Tool",
    "version": "1.0.0"
  },
  "functions": [
    {
      "name": "status",
      "description": "Return current status.",
      "parameters": [
        {
          "name": "depth",
          "description": "Detail depth.",
          "schema": {"type": "integer"}
        }
      ],
      "return": {
        "name": "result",
        "schema": {"type": "object"}
      }
    }
  ]
}
```

#### POST /toolkit/{toolId}/call

Request body:

```json
{
  "id": "call-001",
  "name": "status",
  "arguments": {
    "depth": 1
  }
}
```

Response:

```json
{
  "id": "call-001",
  "result": {
    "ok": true
  }
}
```

#### POST /toolkit/{toolId}/streamCall

Request body: same as `/toolkit/{toolId}/call`.

Response: `text/event-stream`, suitable for long-running functions or
incremental results.

### Errors

If the tool service is unavailable, returns `503`:

```json
{"error": "OpenTool service unavailable"}
```

## ModelKit (Proxy to Model Services)

ModelKit is the task-oriented gateway for direct model access. Use AgentKit
when you need agents, sessions, tools, or multi-step orchestration; use
ModelKit when you need to call a model capability directly.

ModelKit exposes stable task routes and forwards requests to the matching local
or remote model backend. Request bodies, query parameters, and most headers are
passed through to the upstream service. The gateway only adds routing,
model-resolution, metrics, and compatibility handling.

ModelKit routes do not require an AgentOS bearer token. For remote models, the
gateway resolves provider credentials from the registered model metadata or the
kernel default LLM configuration.

### Endpoint Summary

| Endpoint | Description |
| --- | --- |
| `GET /modelkit/models` | List available models in the task-oriented ModelKit schema |
| `GET /modelkit/chat/models` | List chat models in OpenAI-compatible format |
| `GET /modelkit/chat/v1/models` | Alias for `/modelkit/chat/models` |
| `ALL /modelkit/chat` | Forward to the chat default endpoint (`/chat/completions`) |
| `ALL /modelkit/chat/*` | Forward to a custom chat upstream path |
| `POST /modelkit/chat/v1/messages` | Anthropic Messages API (see [Anthropic Messages and OpenAI Responses](#anthropic-messages-and-openai-responses)) |
| `POST /modelkit/chat/v1/messages/count_tokens` | Anthropic token counting |
| `POST /modelkit/chat/v1/responses` | OpenAI Responses API |
| `ALL /modelkit/embedding` | Forward to the embedding default endpoint (`/embeddings`) |
| `ALL /modelkit/embedding/*` | Forward to a custom embedding upstream path |
| `ALL /modelkit/asr` | Forward to the ASR default endpoint (`/audio/transcriptions`) |
| `ALL /modelkit/asr/*` | Forward to a custom ASR upstream path |
| `ALL /modelkit/tts` | Forward to the TTS default endpoint (`/audio/speech`) |
| `ALL /modelkit/tts/*` | Forward to a custom TTS upstream path |
| `ALL /modelkit/decision` | Forward to the decision-model default endpoint (`/systemone`, i.e. upstream `/v1/systemone`) |
| `ALL /modelkit/decision/*` | Forward to a custom decision-model upstream path |
| `GET /modelkit/app-models` | List all app-registered models |
| `POST /modelkit/app-models` | Register a model from a third-party app |
| `PUT /modelkit/app-models/<id>` | Update an app-registered model |
| `DELETE /modelkit/app-models/<id>` | Unregister an app-registered model |
| `POST /modelkit/app-models/<id>/toggle` | Toggle an app-registered model's disabled state |

### Common Schemas

#### ModelInfo

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `id` | `string` | Yes | Model ID used by the gateway for routing and lookup; unique within the list. `local` / `platform` models use a 12-character hash-style ID, `custom` models use an ID generated at creation, and `app` models use a 12-character hashid the gateway generates when the app registers the model (for example `6f78dcce6717`). See [Model IDs and Addressing](#model-ids-and-addressing). |
| `name` | `string` | Yes | Upstream model name. For remote models, the gateway may rewrite request body `model` from `id` to this value before forwarding. |
| `alias` | `string` | Yes | Human-friendly model alias. |
| `description` | `string` | Yes | Model description from the service locator. |
| `task` | `string` | Yes | `chat`, `embedding`, `asr`, `tts`, or `decision` (decision models, llama.cpp `/v1/systemone`). |
| `input` | `string[]` | Yes | Input modalities, such as `text`, `image`, or `audio`. Multimodal decision models (such as Clef) accept `image`. |
| `output` | `string[]` | Yes | Output modalities, such as `text`, `audio`, or `decisions` (decision models). |
| `capabilities` | `ModelCapabilities` | Yes | Capability flags. |
| `contextWindowSize` | `number` | No | Context window size when provided by the backing model metadata. |
| `maxOutputTokens` | `number` | No | Maximum number of tokens a chat model can generate in a single response (for platform models, the platform's `maxTokens`). **Only chat models report it**: embedding, asr, tts and decision models do not generate text, so the field is omitted for them. Local chat models report the smaller of their configured cap and a default derived from the current context window, which leaves room for the prompt (1/2 of `contextWindowSize` up to 8192, otherwise 1/4, or 1/2 for reasoning models, capped at 32768), so shrinking the context lowers it automatically. Platform, custom and app chat models report their own value; when it is not set but `contextWindowSize` is present they report the same number as `contextWindowSize`. Omitted when both are unknown. It is model metadata, not a per-request limit: the gateway does not inject or recompute `max_tokens`, requests are forwarded as sent. |
| `isRemote` | `boolean` | Yes | Whether the model is served by a remote provider route. |
| `isCustom` | `boolean` | Yes | Whether the model is custom/user-defined. |
| `source` | `string` | Yes | Mutually exclusive origin of the model: `local`, `platform`, `custom`, or `app`. Clients should group and label models by this field instead of deriving a category from `isRemote` / `isCustom` / `isAppModel`. See [Model Source](#model-source). |
| `isAppModel` | `boolean` | No | Present and `true` when the model was registered by a third-party app via the App Model Registration API. |
| `appBundleId` | `string` | No | Bundle ID of the third-party app that registered this model. Only present for app-registered models. |
| `appName` | `string` | No | Human-readable name of the app that registered this model, for grouping in model pickers. Only present for app-registered models (`source` = `app`); falls back to `appBundleId` when the app did not provide a name. |
| `isBenefitCard` | `boolean` | No | Present and `true` when the model is served through one of the user's benefit cards. A benefit card model is still a platform model: `source` stays `platform`. See [Benefit Card Models](#benefit-card-models). |
| `benefitCardId` | `string` | No | ID of the benefit card the model belongs to. Only present for benefit card models. |
| `benefitCardName` | `string` | No | Display name of the benefit card, for grouping in model pickers. Only present for benefit card models. |
| `billingType` | `string` | No | How a system model is billed: `free`, `plan` or `payAsYouGo`. Only present for platform models that are not benefit card models, and only when the gateway knows it. See [Billing Type](#billing-type). |

#### Model Source

`source` is a single, mutually exclusive classification derived by the gateway.
It replaces the implicit combination of the boolean flags, which could not
distinguish app-registered models from platform models (both are
`isRemote: true, isCustom: false`).

| `source` | Meaning | Derived when |
| --- | --- | --- |
| `app` | Registered by a third-party app through `/modelkit/app-models`. | `isAppModel` is `true` (highest priority) |
| `local` | Runs on this device. | Not an app model and `isRemote` is `false` |
| `custom` | A remote model the user configured. | Not an app model, `isRemote` is `true`, and `isCustom` is `true` |
| `platform` | A remote model provided by the AgentOS platform. | Any other remote model |

The boolean fields `isRemote`, `isCustom`, `isAppModel` and `appBundleId` are
kept unchanged for backward compatibility. Run location (on-device vs. cloud)
is secondary information; do not fold it into the group name.

Suggested labels for model pickers (same wording as the AgentOS desktop model
manager): `local` → "Local Models", `platform` → "Platform Models", `custom` →
"Custom Models", `app` → "App · {appName}" (one group per app).

#### Benefit Card Models

Models served through a benefit card the user owns are platform models, so their
`source` is `platform`. They carry three extra flat fields, in the same way app
models carry `isAppModel` / `appBundleId` / `appName`:

```json
{
  "id": "6f78dcce6717",
  "name": "deepseek-v4-flash",
  "alias": "deepseek-v4-flash",
  "source": "platform",
  "isBenefitCard": true,
  "benefitCardId": "card-1",
  "benefitCardName": "Pro card"
}
```

`name` and `alias` are the plain model values, so the same model can be listed
several times: once for the plan or pay-as-you-go and once per benefit card that
includes it. Tell the entries apart with `isBenefitCard` / `benefitCardId`, and
call a specific one with its `id` (see [Model IDs and Addressing](#model-ids-and-addressing)).
Suggested label for model pickers: `isBenefitCard` → "Benefit card · {benefitCardName}"
(one group per card). The fields are omitted for every other model.

#### Billing Type

System models (`source` = `platform`) that are **not** benefit card models carry a
`billingType` that says how a call to them is paid:

| `billingType` | Meaning |
| --- | --- |
| `free` | Served by the free plan, which every account without a subscription is on. |
| `plan` | Included in the user's paid subscription plan. |
| `payAsYouGo` | Billed to the account balance by actual usage. |

```json
{
  "id": "subscription:6f78dcce6717",
  "name": "deepseek-v4-flash",
  "source": "platform",
  "billingType": "payAsYouGo"
}
```

Benefit card models never carry it (they are billed through their card), and neither do local, custom
and app models. The field is also omitted when the gateway cannot tell, for example on a server without billing.
Suggested badges for model pickers: a small mark per type ("Free", "Plan", "Pay as you go").

#### Model IDs and Addressing

Every `id` returned by `GET /modelkit/models` can be used verbatim as the
`model` field of a request, and the gateway routes it to exactly that model.
The shape of the `id` depends on the source:

| `source` | `id` shape | Notes |
| --- | --- | --- |
| `local` | 12 hex characters | Derived from the running local instance. |
| `platform` | 12 hex characters | Derived from the platform model's server-side ID. A benefit card model has its own server-side ID per card, so the same model offered by two cards gets two different `id`s. |
| `custom` | ID generated at creation | Stable after creation. The admin API may omit `id` when creating a custom model, in which case the gateway generates one; a supplied `id` must not collide with any existing model. |
| `app` | 12 hex characters | Generated by the gateway at registration: the first 12 hex characters of `sha256("<bundleId>:<name>")` (`name` trimmed). The registration response returns it and the app uses it to maintain the model afterwards. The same app and `name` always give the same ID, and different apps get different IDs even for the same `name`. Custom-model creation checks against all existing models. |

The `bundleId` of an app registering models is restricted to
`[A-Za-z0-9._-]` (1-128 characters); registration requests from other
`bundleId`s are rejected with `400`.

**Resolution order.** The `model` of a request may be an `id`, or an `alias` /
`name` (kept for older callers). The gateway looks it up in this order and stops
at the first hit:

1. Exact `id` (all models, including the hashid of app models);
2. `alias`, then `name`, of first-party models (`local` / `platform` / `custom`);
3. `alias`, then `name`, of app models.

This guarantees that an app cannot "hijack" requests for a first-party model by
giving its own model the same `alias` / `name` / `id`: first-party models always
win. When several models match at the same level, the first one in the list is
used and the gateway logs a warning listing every candidate `id`.

**Recommendation.** Callers should use the full `id` from
`GET /modelkit/models` (or from the registration response) and not rely on
`alias` / `name`.

**List de-duplication.** While assembling `GET /modelkit/models` the gateway
de-duplicates by `id`: on a duplicate, a first-party model wins over an app
model and, within the same tier, the first occurrence wins; the dropped entry is
logged as a warning. This is a safety net and does not trigger under normal
operation.

#### ModelCapabilities

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `vision` | `boolean` | Yes | Whether the chat model accepts image input. Vision-language models use `/modelkit/chat`; there is no separate vision task route. |
| `tool_call` | `boolean` | Yes | Whether tool/function calling is supported. |
| `stream` | `boolean` | Yes | Whether streaming responses are supported. |
| `reasoning` | `boolean` | Yes | Whether reasoning output is supported by the model metadata. |

#### Common Request Fields

ModelKit forwards the upstream model service protocol. For OpenAI-compatible
backends, the following fields are commonly used:

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `model` | `string` | Usually | Model identifier. Prefer the unique `id` returned by `GET /modelkit/models`; the gateway also accepts a resolvable model `name` for compatibility. For `/modelkit/chat`, if omitted, the gateway may use the kernel default LLM configuration. |
| `stream` | `boolean` | No | When true, chat responses are streamed as `text/event-stream`. The gateway also treats requests with `Accept: text/event-stream` as streaming requests. |
| `base_url` | `string` | No | Optional base URL hint for metrics. Routing still resolves through the model registry and service locator. |

### Routing Contract

ModelKit path prefixes select a task. The task root maps to a default upstream
endpoint. A sub-path is forwarded as the requested upstream path.

| Public Path | Task | Default Upstream Path | Typical Content Type | Typical Response |
| --- | --- | --- | --- | --- |
| `/modelkit/chat` | `chat` | `/chat/completions` | `application/json` | JSON chat completion or SSE stream |
| `/modelkit/embedding` | `embedding` | `/embeddings` | `application/json` | JSON embedding response |
| `/modelkit/asr` | `asr` | `/audio/transcriptions` | `multipart/form-data` | JSON or text transcription |
| `/modelkit/tts` | `tts` | `/audio/speech` | `application/json` | Audio bytes or provider response |
| `/modelkit/decision` | `decision` | `/systemone` | `application/json` | JSON `answers` (per-question result, probabilities and confidence) |

Examples:

| Request Path | Forwarding Behavior |
| --- | --- |
| `POST /modelkit/chat` | Uses the chat task default endpoint |
| `POST /modelkit/chat/v1/chat/completions` | Forwards to the chat backend with that explicit path |
| `GET /modelkit/tts/audio/voices` | Forwards to the TTS backend voice-list endpoint |

For chat responses, ModelKit normalizes OpenAI-compatible JSON and SSE details
where needed, including `data: ` SSE framing, `reasoning_content`, and tool-call
delta compatibility. For TTS voice-list responses, filesystem paths in voice
keys may be reduced to basenames.

### Endpoints

#### GET /modelkit/models

Lists available models in the task-oriented wire schema. Each entry carries
`task` (`chat` / `embedding` / `asr` / `tts` / `decision`), `input` / `output` modalities,
and a `capabilities` block (`vision`, `tool_call`, `stream`, `reasoning`).
`id` is the unique model identifier used by the gateway for routing and lookup:
a 12-character hash-style ID for local / platform models, and the hashid the
gateway generated at registration for app-registered models (see
[Model IDs and Addressing](#model-ids-and-addressing)).
Treat `name` and `alias` as display/provider metadata, not as the canonical ID.

Response: `200 OK` (`ModelInfo[]`)

```json
[
  {
    "id": "7f3a91c2de4b",
    "name": "Qwen 3 8B",
    "alias": "qwen3-8b",
    "description": "Text generation model",
    "task": "chat",
    "input": ["text"],
    "output": ["text"],
    "capabilities": {
      "vision": false,
      "tool_call": true,
      "stream": true,
      "reasoning": true
    },
    "contextWindowSize": 8192,
    "maxOutputTokens": 4096,
    "isRemote": false,
    "isCustom": false,
    "source": "local"
  },
  {
    "id": "b21d5e08a7c3",
    "name": "Julia-1",
    "alias": "julia-1",
    "description": "Decision model (llama.cpp /v1/systemone)",
    "task": "decision",
    "input": ["text"],
    "output": ["decisions"],
    "capabilities": {
      "vision": false,
      "tool_call": false,
      "stream": false,
      "reasoning": false
    },
    "contextWindowSize": 4096,
    "isRemote": false,
    "isCustom": false,
    "source": "local"
  },
  {
    "id": "c94e07b1d2f6",
    "name": "deepseek-v4-flash",
    "alias": "deepseek-v4-flash-jm",
    "description": "Chat model registered by a third-party app",
    "task": "chat",
    "input": ["text"],
    "output": ["text"],
    "capabilities": {
      "vision": false,
      "tool_call": true,
      "stream": true,
      "reasoning": true
    },
    "isRemote": true,
    "isCustom": false,
    "source": "app",
    "isAppModel": true,
    "appBundleId": "com.example.jmtest",
    "appName": "JMtest App"
  }
]
```

#### ALL /modelkit/chat

Forwards a chat/text-generation or vision-language request to the resolved chat
backend. The root path maps to the upstream `/chat/completions` endpoint.
Vision-language models are selected by choosing a chat model whose
`capabilities.vision` is `true`.

Common JSON request body:

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `model` | `string` | No | Stable model `id` from `/modelkit/models`. If omitted, the gateway may use the kernel default LLM config. |
| `messages` | `object[]` | Yes | OpenAI-compatible chat messages. For vision models, message content may include text and image parts supported by the upstream backend. |
| `stream` | `boolean` | No | Stream the response as SSE when supported. |
| `tools` | `object[]` | No | OpenAI-compatible tool definitions when the model supports tool calling. |

Example request:

```bash
curl -X POST http://localhost:8888/modelkit/chat \
  -H 'Content-Type: application/json' \
  -d '{
    "model": "7f3a91c2de4b",
    "messages": [
      {"role": "user", "content": "Write a one-sentence product tagline."}
    ]
  }'
```

Example response:

```json
{
  "id": "chatcmpl-001",
  "object": "chat.completion",
  "model": "Qwen 3 8B",
  "choices": [
    {
      "index": 0,
      "message": {
        "role": "assistant",
        "content": "AgentOS turns local and remote AI capabilities into one programmable workspace."
      },
      "finish_reason": "stop"
    }
  ],
  "usage": {
    "prompt_tokens": 18,
    "completion_tokens": 14,
    "total_tokens": 32
  }
}
```

Streaming example:

```bash
curl -N -X POST http://localhost:8888/modelkit/chat \
  -H 'Content-Type: application/json' \
  -H 'Accept: text/event-stream' \
  -d '{
    "model": "7f3a91c2de4b",
    "stream": true,
    "messages": [
      {"role": "user", "content": "List two launch risks."}
    ]
  }'
```

Streaming response: `text/event-stream`

```text
data: {"choices":[{"index":0,"delta":{"role":"assistant","content":""}}]}

data: {"choices":[{"index":0,"delta":{"content":"Dependency readiness"}}]}

data: [DONE]
```

#### Anthropic Messages and OpenAI Responses

Besides OpenAI Chat Completions, `/modelkit/chat/*` relays the **Anthropic
Messages** API and the **OpenAI Responses** API, so Anthropic SDKs, Claude Code
and OpenAI Responses clients can use any AgentOS chat model. The protocol is
selected by the request path:

| Path | Protocol |
| --- | --- |
| `/modelkit/chat`, `/modelkit/chat/v1/chat/completions` | OpenAI Chat Completions (default) |
| `POST /modelkit/chat/v1/messages` | Anthropic Messages |
| `POST /modelkit/chat/v1/messages/count_tokens` | Anthropic token counting |
| `POST /modelkit/chat/v1/responses` | OpenAI Responses |
| `ALL /modelkit/chat/v1/responses/<response_id>[/cancel]` | OpenAI Responses sub-resources |

Behavior:

- **Pass-through, no protocol conversion.** Request bodies, response bodies and
  SSE events are relayed as the upstream produced them. The selected model's
  backend must speak the requested protocol: the bundled local `llama-server`
  supports both; remote models need an upstream that offers the protocol.
- **`model`** works like Chat Completions: use the stable model `id` from
  `/modelkit/models`; for remote models it is rewritten to the upstream model
  name. `GET /modelkit/chat/models` remains the model list for all protocols.
- **Credentials belong to the gateway.** For remote models the client's
  `Authorization`, `x-api-key` and `api-key` headers are never forwarded; SDKs
  that insist on an API key can send any placeholder. Anthropic Messages
  defaults `anthropic-version` to `2023-06-01`; other client headers such as
  `anthropic-beta` are passed through.
- **Chat Completions only transforms.** The Chat Completions compatibility
  shims (SSE re-framing, reasoning field normalization, null-content and
  `reasoning_content` fixes) are not applied to Messages or Responses traffic.
  Context-length errors are normalized for Chat Completions and Responses, and
  forwarded verbatim for Messages so Anthropic clients see the native message.
- **Streaming** is detected by `Accept: text/event-stream` or `"stream": true`,
  exactly as for Chat Completions. LLM metrics (first token, tokens per second,
  completion tokens) understand all three stream formats.

Upstream endpoint resolution for remote models:

- Known official provider hosts use that provider's dedicated endpoint and
  credential scheme (below). The configured host is preserved, so region
  specific hosts such as `api.moonshot.cn` / `api.moonshot.ai` keep working for
  the account's region.
- Any other host (self-hosted gateways, NewAPI/LiteLLM/OpenRouter style
  aggregators, local servers) keeps the generic behavior: the request path
  (`/v1/messages`, `/v1/responses`, ...) is appended to the model's base URL
  with the usual version-segment handling, and a base URL that ends in
  `/chat/completions` is reduced to its API root first. Anthropic Messages
  sends both `x-api-key` and `Authorization: Bearer`; Responses sends
  `Authorization: Bearer`.
- On an official host, a protocol the provider does not offer is rejected by the
  gateway with `400` / `unsupported_protocol` instead of being sent upstream.

| Provider (hosts) | Messages upstream path (credential) | Responses upstream path |
| --- | --- | --- |
| OpenAI (`api.openai.com`) | not offered | `/v1/responses` |
| Anthropic (`api.anthropic.com`) | `/v1/messages` (`x-api-key`) | not offered |
| DeepSeek (`api.deepseek.com`) | `/anthropic/v1/messages` (`x-api-key`) | `/responses` |
| Qwen (`dashscope.aliyuncs.com`, `dashscope-intl.aliyuncs.com`, `dashscope-us.aliyuncs.com`) | `/apps/anthropic/v1/messages` (`x-api-key`) | `/compatible-mode/v1/responses` (adds `x-dashscope-sse: enable` when streaming) |
| GLM (`open.bigmodel.cn`, `api.z.ai`) | `/api/anthropic/v1/messages` (`x-api-key`) | not offered |
| Kimi (`api.moonshot.cn`, `api.moonshot.ai`) | `/anthropic/v1/messages` (`Authorization: Bearer`) | `/v1/responses` |
| MiniMax (`api.minimax.io`, `api.minimaxi.com`) | `/anthropic/v1/messages` (`x-api-key`) | not offered |
| Doubao (`ark.cn-beijing.volces.com`) | `/api/compatible/v1/messages` (`x-api-key`) | `/api/v3/responses` |
| Hunyuan (`tokenhub.tencentcloudmaas.com`) | `/v1/messages` (`x-api-key`) | `/v1/responses` |

Limitations:

- Platform (AgentOS cloud) models are served by an upstream that only offers
  Chat Completions, so Messages / Responses requests for them fail with the
  upstream's own `404`. Use `/modelkit/chat/v1/chat/completions` for those.
- `GET` / `DELETE` / `cancel` on `/v1/responses/<response_id>` carry no `model`
  field, so they are sent to the default local chat service, not to the remote
  model that created the response.

Anthropic Messages example:

```bash
curl -X POST http://localhost:8888/modelkit/chat/v1/messages \
  -H 'Content-Type: application/json' \
  -H 'anthropic-version: 2023-06-01' \
  -d '{
    "model": "7f3a91c2de4b",
    "max_tokens": 256,
    "messages": [
      {"role": "user", "content": "Write a one-sentence product tagline."}
    ]
  }'
```

```json
{
  "id": "msg_001",
  "type": "message",
  "role": "assistant",
  "model": "Qwen 3 8B",
  "content": [
    {
      "type": "text",
      "text": "AgentOS turns local and remote AI capabilities into one programmable workspace."
    }
  ],
  "stop_reason": "end_turn",
  "usage": {"input_tokens": 18, "output_tokens": 14}
}
```

OpenAI Responses example:

```bash
curl -X POST http://localhost:8888/modelkit/chat/v1/responses \
  -H 'Content-Type: application/json' \
  -d '{
    "model": "7f3a91c2de4b",
    "input": "Write a one-sentence product tagline."
  }'
```

```json
{
  "id": "resp_001",
  "object": "response",
  "status": "completed",
  "model": "Qwen 3 8B",
  "output": [
    {
      "type": "message",
      "role": "assistant",
      "content": [
        {
          "type": "output_text",
          "text": "AgentOS turns local and remote AI capabilities into one programmable workspace."
        }
      ]
    }
  ],
  "usage": {"input_tokens": 18, "output_tokens": 14, "total_tokens": 32}
}
```

SDK configuration:

```python
# Anthropic SDK / Claude Code (ANTHROPIC_BASE_URL=http://localhost:8888/modelkit/chat)
from anthropic import Anthropic

client = Anthropic(base_url="http://localhost:8888/modelkit/chat", api_key="not-needed")
client.messages.create(
    model="7f3a91c2de4b",
    max_tokens=256,
    messages=[{"role": "user", "content": "Hello"}],
)

# OpenAI SDK, Responses API
from openai import OpenAI

client = OpenAI(base_url="http://localhost:8888/modelkit/chat/v1", api_key="not-needed")
client.responses.create(model="7f3a91c2de4b", input="Hello")
```

#### ALL /modelkit/embedding

Forwards an embedding request to the resolved embedding backend. The root path
maps to the upstream `/embeddings` endpoint.

Common JSON request body:

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `model` | `string` | Yes | Stable embedding model `id` from `/modelkit/models`. |
| `input` | `string` or `string[]` | Yes | Text to embed. |

Example request:

```bash
curl -X POST http://localhost:8888/modelkit/embedding \
  -H 'Content-Type: application/json' \
  -d '{
    "model": "bge-large-zh-v1.5-q8_0",
    "input": "AgentOS model gateway"
  }'
```

Example response:

```json
{
  "object": "list",
  "data": [
    {
      "object": "embedding",
      "index": 0,
      "embedding": [0.0123, -0.0456, 0.0789]
    }
  ],
  "model": "bge-large-zh-v1.5-q8_0"
}
```

#### ALL /modelkit/asr

Forwards a speech-to-text request to the resolved ASR backend. The root path
maps to the upstream `/audio/transcriptions` endpoint.

Common multipart request fields:

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `model` | `string` | Yes | Stable ASR model `id` from `/modelkit/models`. |
| `file` | `file` | Yes | Audio file to transcribe. |
| `language` | `string` | No | Language hint, if supported by the upstream backend. |
| `response_format` | `string` | No | Provider-specific response format, such as `json` or `text`. |

Example request:

```bash
curl -X POST http://localhost:8888/modelkit/asr \
  -F model=whisper-local \
  -F file=@sample.wav \
  -F response_format=json
```

Example response:

```json
{
  "text": "Welcome to AgentOS."
}
```

#### ALL /modelkit/tts

Forwards a text-to-speech request to the resolved TTS backend. The root path
maps to the upstream `/audio/speech` endpoint.

Common JSON request body:

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `model` | `string` | Yes | Stable TTS model `id` from `/modelkit/models`. |
| `input` | `string` | Yes | Text to synthesize. |
| `voice` | `string` | No | Voice name supported by the upstream backend. |
| `response_format` | `string` | No | Audio format, if supported by the upstream backend. |

Example request:

```bash
curl -X POST http://localhost:8888/modelkit/tts \
  -H 'Content-Type: application/json' \
  -o speech.wav \
  -d '{
    "model": "qwen-tts",
    "input": "Welcome to AgentOS.",
    "voice": "default",
    "response_format": "wav"
  }'
```

Response: audio bytes with the upstream content type, or a provider-specific
JSON response.

Voice-list example:

```bash
curl http://localhost:8888/modelkit/tts/audio/voices
```

#### ALL /modelkit/decision

Forwards decision-model requests (llama.cpp `/v1/systemone`, which returns the
probabilities of typed questions in one forward pass) to the resolved decision
backend. The root path maps to the upstream `/v1/systemone` endpoint. Decision
models do not support the chat / embeddings endpoints, nor streaming.

Common JSON request body:

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `model` | `string` | No | Decision model `id` or name from `/modelkit/models`; the first running decision model is used when omitted. Resolution rules: [Model IDs and Addressing](#model-ids-and-addressing). |
| `state` | `string` / `object` / `array` | Yes | The content to judge; non-string values are serialized to JSON text. |
| `questions` | `object` | Yes | `question id -> {type, instructions, criteria}`; `type` is `choice`, `score` or `noul`. |
| `images` | `string[]` | No | Data URLs for multimodal decision models (such as Clef). |

Request example:

```bash
curl -X POST http://localhost:8888/modelkit/decision \
  -H 'Content-Type: application/json' \
  -d '{
    "model": "Julia-1",
    "state": "Customer message: I was charged twice for my order last week and nobody has replied.",
    "questions": {
      "route": {
        "type": "choice",
        "instructions": "Which team should handle this?",
        "criteria": {"billing": "payments, charges, refunds", "shipping": "delivery, tracking", "technical": "bugs, login problems"}
      },
      "angry": {"type": "noul", "instructions": "Is the customer angry?"}
    }
  }'
```

Response: the upstream JSON, shaped like `{"model": "...", "answers": {"route": {"type": "choice", "choice": "billing",
"probabilities": {...}, "confidence": 0.98}, "angry": {"type": "noul", "noul": 0.89}}, "usage":
{"input_tokens": 128, "output_tokens": 0}}`.

#### GET /modelkit/chat/models

Lists available chat models in the OpenAI-compatible wire format. This endpoint
aggregates all available chat models (remote and local) into a single
`{"object": "list", "data": [...]}` payload, matching the shape that llama.cpp
and OpenAI clients expect. Only models whose resolved task is `chat` are
included.

`GET /modelkit/chat/v1/models` is an alias with the same behavior.

Response: `200 OK`

```json
{
  "object": "list",
  "data": [
    {
      "id": "qwen3-8b (Qwen 3 8B)",
      "aliases": ["Qwen 3 8B", "qwen3-8b"],
      "tags": [],
      "object": "model",
      "created": 1727654400,
      "owned_by": "openai",
      "meta": {
        "n_ctx": 8192
      }
    }
  ]
}
```

The `id` field is a display-oriented label built from the model's alias and
name (format: `alias (name)` when they differ, or just the alias/name). The
`aliases` array contains both `name` and `alias` for lookup flexibility. The
`meta.n_ctx` field carries the context window size when available.

Display labels can collide (for example two apps each registering a model named
`gpt-4o`). So that a client never receives an `id` that points at more than one
model, whenever a label appears more than once in the list **every** entry using
that label falls back to the model's real `id`, while the remaining entries keep
their display label. For exact
addressing, use the `id` returned by `GET /modelkit/models`.

#### App Model Registration API

Third-party applications can register their own models with ModelKit so that
they appear in the unified `/modelkit/models` listing and can be accessed
through the standard ModelKit proxy routes. App-registered models are
persisted and survive gateway restarts.

##### Authentication and ownership

`GET /modelkit/app-models` is open. The **write** endpoints (`POST`, `PUT`,
`DELETE`, and `toggle`) require the Bearer token returned by
`POST /appkit/register`:

```http
Authorization: Bearer <token returned by POST /appkit/register>
```

Every registered model is owned by the `bundleId` that the token was issued
for. The gateway assigns each model an `id` (a 12-character hashid, see
[Model IDs and Addressing](#model-ids-and-addressing)) when it is registered.
The `<id>` path parameter of `PUT` / `DELETE` / `toggle` is looked up only among
the **caller's own models**, so an app cannot modify another app's models:

| Condition | Status |
| --- | --- |
| Token missing or not issued by `POST /appkit/register` | `401` |
| Gateway has no app model storage (registration unsupported) | `501` |
| `POST` without a `name`, or a token whose `bundleId` violates the `bundleId` rules | `400` |
| `PUT` / `DELETE` / `toggle` on an `id` that does not exist among the caller's models (including an `id` that belongs to another app) | `404` |
| `POST` whose body `appBundleId` differs from the token's bundle | `403` |
| `PUT` that would give the model a `name` already used by another model of the same bundle, or `POST` whose generated `id` is still held by a renamed model | `409` |

The tokens identify an app to the local gateway; `POST /appkit/register`
itself does not authenticate the caller, so this protects apps from each other
and from mistakes, under the same trust model as the other Kits.

All write requests must be UTF-8 encoded JSON objects. A field of the wrong
type (for example a non-string `name`, or `capabilities` that is not an object)
is rejected with `400` rather than silently ignored.

##### AppModelData Schema

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `id` | `string` | Read-only | The model's ID: a 12-character hashid the gateway generates at registration from `appBundleId + name`. It is returned by the registration response and by `GET /modelkit/app-models`, is identical to the model's `id` in `GET /modelkit/models`, and stays unchanged when the model is renamed. Use it to maintain the model (`PUT` / `DELETE` / `toggle`) and as `"model"` when calling proxy routes such as `/modelkit/chat`. |
| `name` | `string` | Yes | Model display name. For remote models this is the upstream model name; ModelKit rewrites the request `model` field from the `id` to this name. Must be unique among the models registered by the same app; together with `appBundleId` it determines the `id` (see [POST /modelkit/app-models](#post-modelkitapp-models)). |
| `alias` | `string` | No | Human-friendly model alias. |
| `description` | `string` | No | Model description. |
| `task` | `string` | No | Model task: `chat` (default), `embedding`, `asr`, `tts`, or `decision` (case-insensitive; `systemone` and `llm_decision` are accepted as aliases of `decision`). Any other value is rejected with `400`. |
| `provider` | `string` | No | Provider identifier (default: `openai_compatible`). |
| `input` | `string[]` | No | Input modalities (e.g. `["text"]`). Defaults per task; see [Decision models](#decision-models). |
| `output` | `string[]` | No | Output modalities (e.g. `["text"]`). Defaults per task; see [Decision models](#decision-models). |
| `capabilities` | `object` | No | Capability flags: `stream` (bool, default true), `tool_call` (bool, default false), `reasoning` (bool, default true). Forced to `false` for `decision`. |
| `baseUrl` | `string` | No | Model endpoint base URL. |
| `apiKey` | `string` | No | API key for authenticating with the model endpoint. |
| `contextWindowSize` | `number` | No | Context window size. |
| `maxOutputTokens` | `number` | No | Maximum number of tokens the model can generate in a single response. Only reported for chat models (`task` `chat`, the default): for other tasks the value is accepted but never returned. Reported back as `maxOutputTokens` by `GET /modelkit/models` and `GET /modelkit/app-models`. When not provided but `contextWindowSize` is set, the reported value equals `contextWindowSize` (it follows later `contextWindowSize` updates); omitted when both are absent. A non-numeric value is rejected with `400`. |
| `appBundleId` | `string` | No | Bundle ID of the registering app. Optional on write: it is taken from the Bearer token, and if provided it must match the token's bundle. It cannot be changed afterwards. |
| `appName` | `string` | No | Display name of the registering app. Defaults to `appBundleId`. |

When listing app models, the response replaces `apiKey` with `hasApiKey`
(boolean) to avoid exposing credentials.

##### Decision models

A decision model (`"task": "decision"`, llama.cpp `/v1/systemone`) answers
typed questions with probabilities and never generates text. To keep the
registry consistent with the models ModelKit discovers locally, the gateway
normalizes decision registrations regardless of what the caller sends:

| Field | Behavior |
| --- | --- |
| `input` | Only `text` (always) and `image` (optional, for multimodal decision models such as Clef) are kept. Defaults to `["text"]`. `decisions` is an output modality and is dropped from `input`. |
| `output` | Always `["decisions"]`. |
| `capabilities` | `stream`, `tool_call` and `reasoning` are always `false`. |

Conversely, `decisions` is not accepted for any other task: it is dropped from
the `input` / `output` of `chat`, `embedding`, `asr` and `tts` models, which
then fall back to that task's defaults if nothing is left.

Once registered, call it through [`/modelkit/decision`](#all-modelkitdecision)
with `"model"` set to the model's `id`.

##### GET /modelkit/app-models

Lists all models registered by third-party apps. Each entry's `id` is the
hashid returned at registration and equals the model's `id` in
`GET /modelkit/models`.

Response: `200 OK` (`AppModelData[]`)

```json
[
  {
    "id": "6f78dcce6717",
    "name": "GPT-4o",
    "alias": "gpt-4o",
    "description": "OpenAI GPT-4o model",
    "task": "chat",
    "provider": "openai_compatible",
    "input": ["text"],
    "output": ["text"],
    "capabilities": {
      "stream": true,
      "tool_call": true,
      "reasoning": false
    },
    "baseUrl": "https://api.openai.com/v1",
    "hasApiKey": true,
    "contextWindowSize": 128000,
    "maxOutputTokens": 16384,
    "isDisabled": false,
    "appBundleId": "com.example.myapp",
    "appName": "My Example App"
  }
]
```

##### POST /modelkit/app-models

Registers a model from a third-party app. The model will appear in
`GET /modelkit/models` and can be accessed through the standard proxy routes.
Requires a Bearer token (see [Authentication and ownership](#authentication-and-ownership)).

Request body: see AppModelData schema above. `name` is required; the model `id`
is generated by the gateway and must not be supplied.

The gateway derives the `id` as the first 12 hex characters of
`sha256("<bundleId>:<name>")` (`name` trimmed, case-sensitive) and returns it in
the response. Callers should store it and use it both to maintain the model
(`PUT` / `DELETE` / `toggle`) and as `"model"` in requests to route to exactly
this model. The token's `bundleId` must be 1-128 characters from
`[A-Za-z0-9._-]`, otherwise the request is rejected with `400` (this rule is only
enforced when registering models and does not affect any other AppKit feature).

Models of the same app are expected to have different names, so `name` is the
identity of a model within an app: registering a `name` that the same bundle has
already registered **replaces** that model (the response carries
`"updated": true`) and keeps its `id` and its enabled/disabled state, so retrying
a registration never produces duplicate entries. The replacement is complete:
omitted optional fields, including `apiKey`, are reset. Use `PUT` for a partial
update. Different apps may register the same `name`; they get different `id`s.

Notes:

- The name is compared after trimming surrounding whitespace, and the
  comparison is case-sensitive (`GPT-4o` and `gpt-4o` are different models).
- Disabled models still occupy their name; the name becomes available again
  after the model is unregistered with `DELETE` (registering it again yields the
  same `id`).
- A model keeps its `id` when renamed with `PUT`. If a new registration's `name`
  generates an `id` that is still held by a renamed model, it is rejected with
  `409` and nothing is written; unregister that model or pick another `name`.

Example request:

```bash
TOKEN=$(curl -s http://localhost:8888/appkit/register \
  -H 'Content-Type: application/json' \
  -d '{"bundleId":"com.example.myapp"}' | jq -r .token)

curl -X POST http://localhost:8888/modelkit/app-models \
  -H 'Content-Type: application/json' \
  -H "Authorization: Bearer $TOKEN" \
  -d '{
    "name": "GPT-4o",
    "alias": "gpt-4o",
    "description": "OpenAI GPT-4o model",
    "appName": "My Example App",
    "task": "chat",
    "provider": "openai_compatible",
    "input": ["text"],
    "output": ["text"],
    "capabilities": {
      "stream": true,
      "tool_call": true,
      "reasoning": false
    },
    "baseUrl": "https://api.openai.com/v1",
    "apiKey": "sk-...",
    "contextWindowSize": 128000,
    "maxOutputTokens": 16384
  }'
```

Response: `200 OK`

```json
{
  "success": true,
  "id": "6f78dcce6717"
}
```

The model can then be called with the returned `id`:

```bash
curl -X POST http://localhost:8888/modelkit/chat \
  -H 'Content-Type: application/json' \
  -d '{"model": "6f78dcce6717", "messages": [{"role": "user", "content": "Hello"}]}'
```

Example: registering a decision model. Only the identity and endpoint are
needed; `input`, `output` and `capabilities` are filled in as described in
[Decision models](#decision-models):

```bash
curl -X POST http://localhost:8888/modelkit/app-models \
  -H 'Content-Type: application/json' \
  -H "Authorization: Bearer $TOKEN" \
  -d '{
    "name": "Julia-1",
    "task": "decision",
    "baseUrl": "http://127.0.0.1:8080",
    "apiKey": "sk-..."
  }'
```

The stored model is reported by `GET /modelkit/app-models` as
`"task": "decision"`, `"input": ["text"]`, `"output": ["decisions"]` with all
capabilities `false`. It is then listed by `GET /modelkit/models` (but not by
`GET /modelkit/chat/models`), and `POST /modelkit/decision` with
`"model": "b35bf2726675"` (the `id` returned for `Julia-1`) is forwarded to `http://127.0.0.1:8080/v1/systemone`
with the registered `apiKey` as the upstream Bearer token and `model`
rewritten to `Julia-1`.

##### PUT /modelkit/app-models/\<id\>

Updates an existing app-registered model. Requires the Bearer token of the
model's owner. The `<id>` path parameter is the `id` returned at registration and
is looked up only among the caller's own models. Only the fields provided in the request body are updated;
omitted fields retain their current values. The `apiKey` field is only
overwritten when a non-empty value is provided. `appBundleId` cannot be
changed (a different value is rejected with `400`).

Renaming a model (changing `name`) requires the new `name` to be unused by the
app's other models: otherwise the request is rejected with `409` and the model
is left unchanged. The `id` does not change when a model is renamed. Requests
that do not change the name are never blocked by this rule.

When `task` is changed, any of `input`, `output` and `capabilities` that the
request does not provide are reset to the defaults of the new task instead of
keeping the old task's values, and the new task's constraints (for example the
[decision](#decision-models) ones) are applied. An unknown `task` is rejected
with `400`.

Example request:

```bash
curl -X PUT http://localhost:8888/modelkit/app-models/6f78dcce6717 \
  -H 'Content-Type: application/json' \
  -H "Authorization: Bearer $TOKEN" \
  -d '{
    "name": "GPT-4o Updated",
    "description": "Updated description",
    "contextWindowSize": 256000,
    "maxOutputTokens": 32768
  }'
```

Response: `200 OK`

```json
{
  "success": true
}
```

Returns `401` without a valid token, and `404` if the `id` does not exist among
the caller's own models (including when it belongs to another app).

##### DELETE /modelkit/app-models/\<id\>

Unregisters an app-registered model. Requires the Bearer token of the model's
owner.

Example request:

```bash
curl -X DELETE http://localhost:8888/modelkit/app-models/6f78dcce6717 \
  -H "Authorization: Bearer $TOKEN"
```

Response: `200 OK`

```json
{
  "success": true
}
```

Returns `401` without a valid token, and `404` if the `id` does not exist among
the caller's own models (including when it belongs to another app).

##### POST /modelkit/app-models/\<id\>/toggle

Toggles the disabled state of an app-registered model. A disabled model
remains registered but is excluded from active model listings and proxy
routing. Requires the Bearer token of the model's owner.

Example request:

```bash
curl -X POST http://localhost:8888/modelkit/app-models/6f78dcce6717/toggle \
  -H 'Content-Type: application/json' \
  -H "Authorization: Bearer $TOKEN" \
  -d '{}'
```

Response: `200 OK`

```json
{
  "success": true
}
```

Returns `401` without a valid token, and `404` if the `id` does not exist among
the caller's own models (including when it belongs to another app).

### Error Responses

If no local service or remote route is available for the selected task/model,
returns `503`:

```json
{
  "error": "Model \"qwen3-8b\" unavailable",
  "service": "llm_chat"
}
```

If a backend connection error occurs, returns `502`:

```json
{
  "error": "Backend service unavailable",
  "service": "llm_chat",
  "message": "Connection refused"
}
```

Errors generated by the gateway itself follow the native error shape of the
requested protocol, so SDKs can parse them. For Anthropic Messages (`503`
shown; a connection failure is a `502`, a protocol the official provider host
does not offer is a `400`):

```json
{
  "type": "error",
  "error": {
    "type": "api_error",
    "message": "Model \"qwen3-8b\" unavailable"
  }
}
```

For OpenAI Responses the body is `{"error": {"message", "type", "code"}, "service"}`;
`code` is `service_unavailable`, `backend_unavailable` or `unsupported_protocol`.

If the upstream reports a context-window overflow, ModelKit normalizes common
provider-specific errors to `400` (Chat Completions and Responses; Anthropic
Messages errors are forwarded verbatim):

```json
{
  "error": {
    "message": "This model's maximum context length is 8192 tokens. However, your messages resulted in 12000 tokens. Please reduce the length of the messages.",
    "type": "context_length_exceeded",
    "code": "context_length_exceeded",
    "n_prompt_tokens": 12000,
    "n_ctx": 8192
  }
}
```
