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
- **Request-size cap:** Entity-bearing requests (`POST`, `PUT`, `PATCH`, `DELETE`) are capped at 1 MiB
  (1,048,576 bytes) by default. Oversized bodies — whether declared via `Content-Length` or actually streamed —
  are rejected with `413 Payload Too Large` before routing or CSRF handling, so prompt, goal, approval-answer,
  and history-resume/partial endpoints cannot be abused for memory/CPU exhaustion. Configure the cap with
  `Rubik::Web::App.build(..., max_request_bytes:)`, `Rubik::Web::Server.new(..., max_request_bytes:)`, or the
  `bin/rubik-web --max-request-bytes BYTES` flag; the value must be a positive integer. Body-less requests
  (`GET`, including the SSE stream) are unaffected.
- **Remote authentication:** Loopback mode has no auth middleware. When `--allow-remote` is set with `--token <TOKEN>`
  (or `RUBIK_WEB_TOKEN`), `BrowserAuth` accepts either `Authorization: Bearer <TOKEN>` or an HMAC-signed, expiring
  `HttpOnly` cookie (`rubik_web_auth`, 12-hour TTL, `SameSite=Strict`, `Secure` when the trusted request scheme is
  HTTPS). The trusted scheme is direct `rack.url_scheme == "https"`, or — with `--trust-forwarded-proto` (or
  `Server.new(trust_forwarded_proto: true)`) — an `https` first hop of `X-Forwarded-Proto`; `roda.session` uses the
  same trusted scheme. Forwarded headers are ignored by default. A browser gets the cookie
  from `GET /auth` (HTML login form when requesting `GET /` with `Accept: text/html`) and `POST /auth` (CSRF cookie +
  `Origin` check, `303` redirect to `/`). Unauthenticated requests return `401 Unauthorized`; cookie-authenticated
  state-mutating requests still require Roda's CSRF token. Auth responses also send `Content-Security-Policy`,
  `X-Content-Type-Options`, `X-Frame-Options`, `Referrer-Policy`, and `Cache-Control: no-store`.
- **Security audit logging:** Security-relevant events are recorded as structured, single-line audit entries
  (`[AuditLog] ts=... event=... result=allow|deny|anomaly ...`) via the upstream `Rubik::Log` sink when present
  (e.g. `Rubik::Web::AuditLog`; see `lib/rubik/web/audit_log.rb`). Events covered: failed and successful
  authentication (`auth_failed`, `auth_succeeded`), login throttling (`auth_throttled`, HTTP 429), CSRF rejections
  (`csrf_rejected`), `Host` validation rejections (`host_validation_rejected`), session disposal with an active
  turn (`session_disposal_active_turn`), and disposal worker timeouts (`session_disposal_timeout`). Lines carry
  only the event, result, client IP, method, path (never the query string), and small sanitized detail fields —
  tokens, cookies, `Authorization`/CSRF values, request bodies, and `SecretStore` material are never logged, and
  untrusted fields are single-line sanitized and redacted so crafted `Host`/path values cannot forge log lines.
  Logging is best-effort: if `Rubik::Log` is absent or raises, requests are unaffected.

## Endpoints

### UI & Health

| Method | Path | Description |
| :--- | :--- | :--- |
| `GET` | `/` | Render the three-pane workspace HTML shell for the default session |
| `GET` | `/sessions/:id` | Render the workspace HTML shell addressed directly to session `:id` (`Cache-Control: no-store`, `404` unknown, `410` disposed) |
| `GET` | `/workspaces/:workspace_id/sessions/:id` | Render the workspace HTML shell validating the deterministic 12-char SHA-256 `workspace_id` (`404` mismatch/unknown, `410` disposed) |
| `GET` | `/health` | Return JSON status (`ok`) and `rubik-web` version |

### Sessions & History

| Method | Path | Description |
| :--- | :--- | :--- |
| `GET` | `/sessions` | List active and persisted historical sessions scoped to the workspace root (active sessions from other roots are omitted; duplicate transcript ids across search directories resolve to the first confined directory) |
| `POST` | `/sessions` | Create and activate a fresh workspace session (`201 Created`, or `409 Conflict` if a turn is active) |
| `GET` | `/sessions/:id/status` | Return a JSON session status snapshot (`id`, `root_dir`, `model`, `role`, `turn_active`, `cancel_requested`, `goal_active`, `disposed`, `created_at`, `history_size`) plus live running-work counts (`running_subagents`, `running_tasks`, `pending_approvals`, integers >= 0; `0` for disposed sessions); `404` if unknown, `410` if disposed |
| `GET` | `/sessions/:id/transcript` | Read persisted transcript entries for a session (`404` if not found, `422` if the transcript exceeds the bounded size/line/string limits) |
| `POST` | `/sessions/:id/resume` | Resume a historical session into an active workspace session |
| `DELETE` | `/sessions/:id` | Delete every confined persisted transcript matching the id and dispose the in-memory session (`400` if the id is invalid, `404` if unknown or from another root, `409` if its turn is active, CSRF required) |

History listing and transcript reads are workspace-scoped: only active sessions whose `root_dir` matches the default
workspace root and persisted transcripts confined to that workspace's session directories are visible. Transcript reads
are bounded (8 MiB total, 5,000 lines, 256 KiB per line, 8,192 chars per string); oversized transcripts return
`422 Unprocessable Entity` rather than being parsed.

### Turns & Streaming

| Method | Path | Description |
| :--- | :--- | :--- |
| `GET` | `/sessions/:id/events` | Rack 3 SSE stream (`text/event-stream`, `Cache-Control: no-cache`, `X-Accel-Buffering: no`, 15s keepalive comments) |
| `POST` | `/sessions/:id/turns` | Start an agent turn (`prompt`, optional `model`, `plan_only`). A `prompt` beginning with `!` dispatches a headless bang command instead of invoking the LLM. Returns `409 Conflict` if a turn is already active |
| `POST` | `/sessions/:id/goals` | Start an asynchronous goal-mode run (`goal` or `prompt`, optional `model`, `steps`). Returns `202 Accepted` immediately; `422` for blank goals or invalid step counts, `409` if a turn is active |
| `GET` | `/sessions/:id/goals` | Return current goal status (`active`, sanitized `goal_state`, `ledger_enabled`) |
| `POST` | `/sessions/:id/goals/cancel` | Cancel the active goal run (equivalent to `/cancel`) |
| `POST` | `/sessions/:id/cancel` | Request cooperative cancellation of the currently active turn or goal run |

### Asynchronous Goal Mode

`POST /sessions/:id/goals` runs `Rubik::Orchestrator::Loop#run(..., goal_mode: true)` on a dedicated worker thread so
Puma request threads never block on the LLM. It shares the session's single-active-turn slot: overlapping goal or turn
starts return `409 Conflict`. Routing uses `task_type: :goal`; the step budget defaults to `agent.goal_max_steps` (100)
and can be overridden per request with `steps` (1–10,000).

For the duration of the run, rubik's UI-agnostic goal coeffects are provided on the session's
`Rubik::Runtime::Context`:

- `Rubik::Coeffects::GOAL_STATE` — a `Rubik::Orchestrator::GoalState` started with `start!(goal_text, goal_steps)`;
  backs `rubik://goal/state` and emits `goal_finished` / `goal_suspended` on the EventBus. It remains readable after
  the run as the last goal snapshot.
- `Rubik::Coeffects::GOAL_LEDGER` — when `goal.ledger.enabled` is true, a
  `Rubik::Orchestrator::GoalLedger::Ledger.create!` (with `STORAGE_STORE` and `DMESG` resolved from the session
  context) backs `rubik://goal/ledger` and advertises `update_goal_ledger` to the model.

On terminal completion, failure, or cancellation the ledger is finalized and revoked via
`Rubik::Runtime::Manager#unprovide(Rubik::Coeffects::GOAL_LEDGER)` — the same public API rubik's CLI uses — so
subsequent regular turns no longer advertise `update_goal_ledger`. Cancellation is cooperative through
`Rubik::Orchestrator::TaskCancellation` (the same token as regular turns) and session disposal drains the worker before
disposing the runtime context. All goal SSE payloads pass through `PayloadSanitizer`.

### Virtual Buffer (Staged Edits)

| Method | Path | Description |
| :--- | :--- | :--- |
| `GET` | `/sessions/:id/buffer` | Return dirty file list, unified diff (`buffer_manager.diff_all`), and line stats (`stats: { files, additions, deletions }`). Sends a strong `ETag` (SHA-256 over the diff, dirty files, and stats); a matching `If-None-Match` request returns `304 Not Modified` with an empty body |
| `POST` | `/sessions/:id/buffer/apply` | Flush staged edits to disk (`paths`, optional `force: true` for baseline conflict override) |
| `POST` | `/sessions/:id/buffer/discard` | Discard staged edits (`paths` or all dirty files) |
| `GET` | `/sessions/:id/buffer/snapshots` | List available snapshot IDs and metadata (`id`, `timestamp`, `created_at`, `files`, `file_count`) plus current `auto_apply` mode; staged file contents are never serialized |
| `POST` | `/sessions/:id/buffer/undo` | Restore the previous snapshot via `SnapshotStore#undo` and refresh buffer/diff state (`restored: false` when no snapshots exist) |
| `POST` | `/sessions/:id/buffer/rollback` | Restore a specific snapshot (`snapshot_id`, 12 lowercase hex chars per `SnapshotStore::SNAPSHOT_ID_PATTERN`); `422` for malformed IDs, `404` for unknown IDs |
| `GET` | `/sessions/:id/buffer/auto_apply` | Return the session's in-memory `buffer.auto_apply` mode (always `manual` on a new session) and `allowed_modes` |
| `POST` | `/sessions/:id/buffer/auto_apply` | Explicitly opt in to `"manual"`, `"on_test"`, `"on_finish"`, or `"always"` for this session only, synchronizing `buffer.auto_apply`, `subagents.auto_apply_buffer` (kept `false` so subagents follow the mode ladder), and `buffer.model_can_apply` (preserving explicit user `false`) in memory without writing `~/.rubik/config.yml` or `.rubik/config.yml`; `422` for invalid modes |

All `POST` endpoints above require CSRF tokens and refuse mutation while a turn is active (`409`).

### Quality Actions

| Method | Path | Description |
| :--- | :--- | :--- |
| `POST` | `/sessions/:id/quality_actions` | Run a fixed allowlisted action (`action`: `"test"`, `"lint"`, or `"format"`, optional `paths` confined via `Buffer::Manager#sanitize_path`). Returns `{ action, ok, exit_code, output, ... }` and streams sanitized output over SSE. `422` for unknown actions or paths outside the workspace; `403` without CSRF; `409` during an active turn. |

- **`test`** selects the first fixed argv runner whose marker file exists in the session's `root_dir`
  (`Gemfile` → `bundle exec rake test`, `Rakefile` → `rake test`, `pyproject.toml` → `python3 -m pytest -q`,
  `package.json` → `npm test -- --silent`, `go.mod` → `go test ./...`, `Cargo.toml` → `cargo test`,
  `shard.yml` → `crystal spec`) with `chdir: session.root_dir` and a 60s timeout. No browser-supplied
  command strings are ever executed. When the session's `auto_apply` mode is `on_test` or `always`,
  staged edits are applied before the test run so tests exercise the buffer.
- **`lint`** calls `Rubik::Adapter::Registry#get(lang).check_syntax(file_path)` for each target's language.
  Staged (unapplied) files are checked through a temporary copy so the workspace is never written;
  file-path-agnostic adapters (`verifies_file_path? == false`, e.g. `cargo check`) are skipped.
- **`format`** stages formatted Ruby (`.rb`) content in the virtual buffer using
  `rubocop --force-default-config --format quiet --autocorrect --stdin <path>` with stdin fed from
  staged content. `BaseAdapter#format_code` writes to disk (`rubocop -a`) and would violate Virtual
  Buffer Safety, so it is deliberately not called; non-Ruby files return an actionable failure
  (`ok: false`, exit `127`) instructing the user to apply before formatting.

Output is stripped of ANSI escape sequences and control characters, redacted with
`PayloadSanitizer.redact_text`, capped at 16 KiB, and published as `quality_action_output` SSE chunks.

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
| `GET` | `/sessions/:id/tasks` | Read-only list of session background tasks and recent log tails (`PayloadSanitizer`-redacted) |
| `GET` | `/sessions/:id/dmesg` | Read-only tail of the session kernel `dmesg` ring (`?limit=`, default 50, max 200; redacted) |

### HTML Partials (htmx 4)

Server-rendered HTML fragments live under `/sessions/:id/partials/*` (`Content-Type: text/html; charset=utf-8`,
`Cache-Control: no-store`), leaving all JSON API endpoints above unchanged. Every `POST`/`DELETE` partial action
requires CSRF (`403`), unknown sessions return `404`, and disposed sessions return `410`. Partial-route errors —
including unknown partials and unmatched verbs — return an empty `text/html` body with an escaped `rubik:toast`
trigger (`HX-Trigger`) instead of a JSON error body, so htmx 4xx DOM swaps never insert error markup. JSON API
endpoints keep their JSON error shape.

| Method | Path | Description |
| :--- | :--- | :--- |
| `POST` | `/sessions/:id/partials/tool_card` | Render a sanitized tool-call / tool-result card (morphed in place via `outerMorph`) |
| `POST` | `/sessions/:id/partials/message` | Render a sanitized user, assistant, or notice message fragment |
| `GET` | `/sessions/:id/partials/transcript` | Render session history (optional `?target=<id>` read-only preview) with OOB title update |
| `GET` | `/sessions/:id/partials/models` | Render accessible model/role listbox options (`role="option"`) |
| `POST` | `/sessions/:id/partials/model` | Switch active model/role and emit OOB label updates + `rubik:model-switched` |
| `POST` | `/sessions/:id/partials/turns` | Start a turn or goal run (`goal_mode=true`) from `#composer-form` (`202` / `409` / `422`) |
| `POST` | `/sessions/:id/partials/cancel` | Cancel the active turn or goal run (`rubik:turn-cancel-result`) |
| `GET` / `POST` | `/sessions/:id/partials/buffer`, `/apply`, `/discard` | Staged files strip, conflict banner, and OOB toolbar/sidebar counts |
| `GET` / `POST` | `/sessions/:id/partials/buffer_recovery`, `/undo`, `/rollback`, `/auto_apply` | Snapshot list, undo/rollback, and in-memory auto-apply controls |
| `GET` / `POST` | `/sessions/:id/partials/history`, `POST .../history/:target_id/resume`, `DELETE .../history/:target_id`, `POST .../sessions/new` | History list with search, OOB count announcement, and `HX-Redirect` to `/sessions/:id` |
| `GET` / `POST` | `/sessions/:id/partials/approvals/:approval_id` | Inline approval and `ask_user` card rendering/resolution |
| `GET` / `POST` | `/sessions/:id/partials/quality_actions`; `GET .../goal`; `POST .../goal/cancel` | Quality status/run, goal banner, and cancellation |
| `GET` | `/sessions/:id/partials/subagents`, `/tasks`, `/dmesg` | Review drawer live status and diagnostics panels |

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
| `!allow-cmd` | Operator-only command allowlist (`add\|list\|remove` token-prefix entries); session scope by default, `--project` opt-in, `--global` rejected |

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
- Quality actions: `quality_action_started`, `quality_action_output`, `quality_action_completed`
- Auto-apply failures: `auto_apply_failed`
- Approvals: `approval_requested`, `approval_resolved`
- Goal mode: `goal_started`, `goal_progress`, `goal_ledger_updated`, `goal_completed`, `goal_cancelled`,
  `goal_failed`, `goal_finished`, `goal_suspended`
- Subagents: `subagent_completed`, `subagent_error_paused`, `subagent_message_to_parent`, `unit_state_changed`,
  `subagent_budget_exhausted`, `subagent_context_compacted`, `subagent_auto_apply_failed`, `subagent_question`

Sensitive keys (API keys, tokens, secrets) are redacted before serialization.

## Status Codes

| Code | Meaning |
| :--- | :--- |
| `200` / `201` / `202` | Success / resource created / async turn or goal accepted |
| `304` | Buffer unchanged (`If-None-Match` matched `ETag`) |
| `400` | Invalid session id or request payload |
| `401` | Missing or invalid remote auth credentials |
| `403` | Invalid `Host` header, missing CSRF token, or failed `Origin` check |
| `404` | Unknown session, approval, snapshot, or transcript |
| `409` | Overlapping turn, active-turn conflict, apply conflict, or already-resolved approval |
| `410` | Session has been disposed |
| `413` | Request body exceeds the configured `max_request_bytes` cap (default 1 MiB) |
| `422` | Invalid or blank payload (e.g., blank prompt/goal, malformed snapshot ID, unknown action, path outside workspace, or oversized transcript) |
| `429` | Login throttled after repeated failed auth attempts, or `Too many sessions` when the in-memory session cap is reached and no idle non-default session can be evicted |
| `503` | `Server shutting down` — new sessions/work are refused while the server drains during shutdown |
