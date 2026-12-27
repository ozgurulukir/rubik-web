# HTTP & SSE API Reference

This page documents the HTTP and Server-Sent Events (SSE) surface exposed by `Rubik::Web::App` (`lib/rubik/web/app.rb`).

Back to [Documentation Index](index.md) | [README](../README.md)

## Security & Headers

- **Host validation:** Every request is checked by `Rack::Protection::HostAuthorization` (`localhost`, `127.0.0.1`, `[::1]` in default loopback mode). Invalid `Host` headers return `403 Forbidden`.
- **CSRF protection:** All `POST` endpoints require a valid CSRF token (`X-CSRF-Token` header or form parameter) issued by Roda `route_csrf`. Missing or invalid tokens return `403 Forbidden`.
- **Remote authentication:** When started with `--allow-remote --token <TOKEN>`, requests must include `Authorization: Bearer <TOKEN>`; unauthorized requests return `401 Unauthorized`.

## Endpoints

### UI & Health

| Method | Path | Description |
| :--- | :--- | :--- |
| `GET` | `/` | Render the three-pane workspace HTML shell |
| `GET` | `/health` | Return JSON status (`ok`) and `rubik-web` version |

### Sessions & History

| Method | Path | Description |
| :--- | :--- | :--- |
| `GET` | `/sessions` | List active and persisted historical sessions |
| `POST` | `/sessions` | Create and activate a fresh workspace session (`201 Created`, or `409 Conflict` if a turn is active) |
| `GET` | `/sessions/:id/transcript` | Read persisted transcript entries for a session (`404` if not found) |
| `POST` | `/sessions/:id/resume` | Resume a historical session into an active workspace session |
| `DELETE` | `/sessions/:id` | Delete a persisted session transcript and dispose the in-memory session (`400` if the id is invalid, `404` if unknown, `409` if its turn is active, CSRF required) |

### Turns & Streaming

| Method | Path | Description |
| :--- | :--- | :--- |
| `GET` | `/sessions/:id/events` | Rack 3 SSE stream (`text/event-stream`, `Cache-Control: no-cache`, `X-Accel-Buffering: no`, 15s keepalive comments) |
| `POST` | `/sessions/:id/turns` | Start an agent turn (`prompt`, optional `model`, `plan_only`). Returns `409 Conflict` if a turn is already active |
| `POST` | `/sessions/:id/cancel` | Request cancellation of the currently active turn |

### Virtual Buffer (Staged Edits)

| Method | Path | Description |
| :--- | :--- | :--- |
| `GET` | `/sessions/:id/buffer` | Return dirty file list, unified diff (`buffer_manager.diff_all`), and line stats (`stats: { files, additions, deletions }`). Sends a strong `ETag` (SHA-256 over the diff, dirty files, and stats); a matching `If-None-Match` request returns `304 Not Modified` with an empty body |
| `POST` | `/sessions/:id/buffer/apply` | Flush staged edits to disk (`paths`, optional `force: true` for baseline conflict override) |
| `POST` | `/sessions/:id/buffer/discard` | Discard staged edits (`paths` or all dirty files) |

### Interactive Approvals

| Method | Path | Description |
| :--- | :--- | :--- |
| `GET` | `/sessions/:id/approvals` | List pending approval / `ask_user` requests for the session |
| `POST` | `/sessions/:id/approvals/:approval_id` | Resolve a pending request (`decision`: `approve` / `deny`, optional `answer`). Returns `404` for unknown IDs and `409` if already resolved |

### Models & Subagents

| Method | Path | Description |
| :--- | :--- | :--- |
| `GET` | `/sessions/:id/models` | List configured models/roles and active selection (secrets stripped) |
| `POST` | `/sessions/:id/model` | Switch active model/role for the session |
| `GET` | `/sessions/:id/subagents` | Return snapshot of recent subagent lifecycle events (`subagents`) plus live supervisor instances with task, status, and result (`live`) |

## SSE Event Types

Events streamed on `GET /sessions/:id/events` include:

- Turn lifecycle: `turn_started`, `chunk`, `chunk_end`, `tool_call`, `tool_result`, `llm_retry`, `turn_finished`, `turn_cancelled`, `turn_error`
- Buffer updates: `buffer_updated`
- Approvals: `approval_requested`, `approval_resolved`
- Subagents: `subagent_completed`, `subagent_error_paused`, `subagent_message_to_parent`, `unit_state_changed`, `subagent_budget_exhausted`, `subagent_context_compacted`, `subagent_auto_apply_failed`, `subagent_question`

Sensitive keys (API keys, tokens, secrets) are redacted before serialization.
