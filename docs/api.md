# HTTP & SSE API Reference

This page documents the HTTP and Server-Sent Events (SSE) surface exposed by `Rubik::Web::App` (`lib/rubik/web/app.rb`).

Back to [Documentation Index](index.md) | [README](../README.md)

## Security & Headers

- **Host validation:** Every request (including the `/auth` login page) is checked by
  `Rack::Protection::HostAuthorization`. Default loopback mode permits `localhost`, `127.0.0.1`, `[::1]`, and `::1`;
  with `--allow-remote` and a wildcard bind (`0.0.0.0`, `::`, `[::]`), permitted hosts also include local non-loopback
  interface addresses from `Socket.ip_address_list` plus the configured `--host`. Invalid `Host` headers return
  `403 Forbidden`.
- **CSRF protection:** All state-mutating requests (`POST`, `DELETE`) require a valid CSRF token (`X-CSRF-Token` header
  or form parameter) issued by Roda `route_csrf`. Missing or invalid tokens return `403 Forbidden`.
- **Remote authentication:** Loopback mode has no auth middleware. When `--allow-remote` is set with `--token <TOKEN>`
  (or `RUBIK_WEB_TOKEN`), `BrowserAuth` accepts either `Authorization: Bearer <TOKEN>` or an HMAC-signed, expiring
  `HttpOnly` cookie (`rubik_web_auth`, 12-hour TTL, `SameSite=Strict`, `Secure` on HTTPS). A browser gets the cookie
  from `GET /auth` (HTML login form when requesting `GET /` with `Accept: text/html`) and `POST /auth` (CSRF cookie +
  `Origin` check, `303` redirect to `/`). Unauthenticated requests return `401 Unauthorized`; cookie-authenticated
  state-mutating requests still require Roda's CSRF token. Auth responses also send `Content-Security-Policy`,
  `X-Content-Type-Options`, `X-Frame-Options`, `Referrer-Policy`, and `Cache-Control: no-store`.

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
| `GET` | `/sessions/:id/status` | Return a JSON session status snapshot (`id`, `root_dir`, `model`, `role`, `turn_active`, `cancel_requested`, `disposed`, `created_at`, `history_size`); `404` if unknown |
| `GET` | `/sessions/:id/transcript` | Read persisted transcript entries for a session (`404` if not found) |
| `POST` | `/sessions/:id/resume` | Resume a historical session into an active workspace session |
| `DELETE` | `/sessions/:id` | Delete a persisted session transcript and dispose the in-memory session (`400` if the id is invalid, `404` if unknown, `409` if its turn is active, CSRF required) |

### Turns & Streaming

| Method | Path | Description |
| :--- | :--- | :--- |
| `GET` | `/sessions/:id/events` | Rack 3 SSE stream (`text/event-stream`, `Cache-Control: no-cache`, `X-Accel-Buffering: no`, 15s keepalive comments) |
| `POST` | `/sessions/:id/turns` | Start an agent turn (`prompt`, optional `model`, `plan_only`). A `prompt` beginning with `!` dispatches a headless bang command instead of invoking the LLM. Returns `409 Conflict` if a turn is already active |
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

## Bang Commands

A `prompt` sent to `POST /sessions/:id/turns` that starts with `!` is parsed with `Rubik::REPL::CommandParser` and
dispatched through `Rubik::REPL::CommandRunner` before the agent loop runs, using a headless-safe
`Rubik::REPL::CommandRegistry` (`lib/rubik/web/headless_commands.rb`). No LLM provider is called.

| Command | Description |
| :--- | :--- |
| `!help [command]` | List headless commands or show usage for one |
| `!status` | Show session id, workspace, model/role, turn state, history and staged file counts |
| `!model [<name> \| role <role>]` | Show or switch the active model/role |
| `!diff` | Show the unified diff and line stats of staged changes |
| `!buffers` | List staged files and diff stats |
| `!apply [--force] [path...]` | Flush staged edits to disk and publish `buffer_updated` |
| `!clear` | Clear in-memory conversation history |
| `!history [count]` | Show recent conversation messages |
| `!subagents` | Show live subagent count and recent sanitized events |
| `!context` | Show workspace index and AST symbol counts |

Multi-line blocks where every line is a bang command are dispatched line by line; a bang-first block mixing prose is
refused. TTY-only names (`!quit`, `!exit`, `!paste`, `!replay`, `!verbose`, `!verbosity`, `!connect`, `!goal`, `!plan`)
and unknown commands return a clear message rather than raising. Command output is sanitized and delivered as a normal
`turn_completed` event with `output:`, recorded in the transcript like any assistant reply.

## Tool Exposure Policy

Web sessions enforce a default-safe tool-exposure policy at the embed boundary: the six runtime/synthesis tools
(`synthesize_tool`, `synthesize_command`, `unsynthesize`, `provide_service`, `repair_runtime_service`,
`exec_repl_command`) are omitted from the LLM tool schemas and fail closed with an actionable policy error if looked
up directly. The policy is controlled solely by local server configuration (`--allow-unsafe-tools` /
`Rubik::Web::Server.new(allow_unsafe_tools: true)`), never by browser requests. See
[TOOL_POLICY.md](TOOL_POLICY.md) for the full CLI-vs-Web exclusion list and rationale.

## SSE Event Types

Events streamed on `GET /sessions/:id/events` include:

- Turn lifecycle: `turn_started`, `chunk`, `chunk_end`, `tool_call`, `tool_result`, `llm_retry`, `turn_finished`,
  `turn_completed`, `turn_cancelled`, `turn_error`
- Buffer updates: `buffer_updated`
- Approvals: `approval_requested`, `approval_resolved`
- Subagents: `subagent_completed`, `subagent_error_paused`, `subagent_message_to_parent`, `unit_state_changed`,
  `subagent_budget_exhausted`, `subagent_context_compacted`, `subagent_auto_apply_failed`, `subagent_question`

Sensitive keys (API keys, tokens, secrets) are redacted before serialization.
