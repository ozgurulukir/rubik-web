---
title: "HTTP & SSE API Reference"
order: 1
category: "Reference"
description: "Complete reference for rubik-web HTTP endpoints, security headers, status codes and Server-Sent Events types."
---

# HTTP & SSE API Reference

This page documents the HTTP and Server-Sent Events (SSE) surface exposed by `Rubik::Web::App` (`lib/rubik/web/app.rb`)
in v0.7.0.

## Security & headers

- **Host validation:** `Rack::Protection::HostAuthorization` checks every request (including `/auth`). Loopback mode
  permits `localhost`, `127.0.0.1`, `[::1]`, `::1`; wildcard `--allow-remote` binds also permit local non-loopback
  interface addresses and the configured `--host`. Invalid hosts return `403 Forbidden`.
- **CSRF protection:** all `POST` and `DELETE` requests require a valid CSRF token (`X-CSRF-Token` header or form
  parameter) issued by Roda `route_csrf`. Missing or invalid tokens return `403 Forbidden`.
- **Request-size cap:** entity-bearing requests are capped at 1 MiB by default (`413 Payload Too Large` when exceeded,
  before routing/CSRF); configure via `--max-request-bytes` / `max_request_bytes:`.
- **Security audit logging:** auth outcomes, login throttling, CSRF/host rejections, and disposal anomalies are
  recorded as structured single-line audit entries (never tokens, cookies, or request bodies).
- **Remote authentication:** loopback mode has no auth middleware. With `--allow-remote` and `--token` (or
  `RUBIK_WEB_TOKEN`), `BrowserAuth` accepts `Authorization: Bearer <TOKEN>` or an HMAC-signed, expiring `HttpOnly`
  cookie (`rubik_web_auth`, 12-hour TTL, `SameSite=Strict`, `Secure` on HTTPS) from the CSRF-guarded `/auth` login form.
  Unauthenticated requests return `401 Unauthorized`.
- **Response headers:** strict `Content-Security-Policy` (`default-src 'self'`), `X-Content-Type-Options`,
  `X-Frame-Options`, `Referrer-Policy`; auth responses send `Cache-Control: no-store`; static assets use
  `Cache-Control: public, max-age=0, must-revalidate`.

## UI & health

| Method | Path | Description |
| :--- | :--- | :--- |
| `GET` | `/` | Render the three-pane workspace HTML shell for the default session |
| `GET` | `/sessions/:id` | Render the workspace HTML shell addressed directly to session `:id` (`Cache-Control: no-store`, `404` unknown, `410` disposed) |
| `GET` | `/workspaces/:workspace_id/sessions/:id` | Render the workspace HTML shell validating the deterministic 12-char SHA-256 `workspace_id` (`404` mismatch/unknown, `410` disposed) |
| `GET` | `/health` | Return JSON status (`ok`) and `rubik-web` version |

## Sessions & history

| Method | Path | Description |
| :--- | :--- | :--- |
| `GET` | `/sessions` | List active and persisted historical sessions scoped to the workspace root. Live registered sessions carry `active: true, live: true` plus a `status` snapshot; persisted-only entries carry `live: false` and no `status` |
| `POST` | `/sessions` | Create and activate a fresh workspace session (`201 Created`, body `{ session_id, activated: true, status }`; `409 Conflict` if a turn is active; `429 Too many sessions` if at capacity and no idle non-default session can be evicted; `503` during shutdown) |
| `GET` | `/sessions/:id/status` | JSON snapshot: `id`, `root_dir`, `model`, `role`, `turn_active`, `cancel_requested`, `goal_active`, `disposed`, `created_at`, `history_size`, plus live running-work counts (`running_subagents`, `running_tasks`, `pending_approvals`, integers >= 0; `0` for disposed sessions); `404` if unknown, `410` if disposed |
| `POST` | `/sessions/:id/activate` | Reattach an existing live parked session as the default (`200`, body `{ session_id, activated: true, reattached: true, status }`); idempotent for the default session. `404` for persisted/evicted/unknown ids, `410` disposed, `409` if a turn is active in the default session, `403` without CSRF; never boots a fresh copy |
| `GET` | `/sessions/:id/transcript` | Read persisted transcript entries (`404` if not found, `422` if oversized) |
| `POST` | `/sessions/:id/resume` | Resume a historical session into an active workspace session |
| `DELETE` | `/sessions/:id` | Delete every confined persisted transcript matching the id and dispose the in-memory session (`400` invalid id, `404` unknown, `409` active turn; CSRF required) |

### Session parking, eviction protection & reattach

`SessionManager` keeps at most 16 live sessions in memory. Switching the default session parks the previous one
instead of disposing it: its conversation history, SSE broadcaster, approval broker, and staged buffer stay attached
to that session id. `GET /sessions` exposes `live: true` and a `status` snapshot for each live registered session so
callers can distinguish a reattachable parked conversation from a persisted-only one (`live: false`, no `status`).

- **Eviction protection:** at capacity, the least-recently-used idle non-default session is evicted. A parked session
  is exempt when `turn_active?` is true or any live running-work count from `Session#status` is positive:
  `running_subagents` (running-state units, uncapped), `running_tasks` (`TaskManager` entries still `:running`),
  or `pending_approvals` (pending approval broker entries). Counts degrade to `0` if a subsystem is unavailable and
  are `0` for disposed sessions. When every non-default candidate is protected, capacity fails with
  `SessionLimitError` → `429 Too many sessions` on creation paths (`POST /sessions`, resume-with-activate, `GET /`,
  and the history/new partials).
- **Reattach semantics:** `POST /sessions/:id/activate` switches the default pointer under the manager lock without
  disposing other sessions, so conversations, SSE broadcasters, and staged buffers remain intact
  (`reattached: true`). Persisted/evicted/unknown ids return `404` and must use the fresh-copy resume path; disposed
  ids return `410`; an active turn in the default session returns `409`; missing/invalid CSRF returns `403`. The HTML
  partial `POST /sessions/:id/partials/history/:target_id/activate` performs the same reattach and answers with
  `HX-Redirect: /sessions/:target_id`.
- **Disposal consequence:** parking does not suspend background work — subagents/tasks keep running invisibly and
  pending approvals keep waiting, while staged changes stay with the parked conversation. Deleting a parked session
  disposes it and cancels its parked work. Upstream `rubik` terminates tasks via `TaskManager#dispose` / `kill_all` →
  `kill` → `Rubik::Platform.kill_tree`, and unwinds subagents via `Supervisor#shutdown_all` (best-effort LIFO
  `kill`/`cleanup`) with **no thread-join guarantee** for subagent worker threads; rubik-web's own disposal bounds its
  turn-worker join to 10s. Mid-turn detach and multi-session concurrent execution remain deferred and are not
  recommended.

## Turns & streaming

| Method | Path | Description |
| :--- | :--- | :--- |
| `GET` | `/sessions/:id/events` | Rack 3 SSE stream (`text/event-stream`, `Cache-Control: no-cache`, `X-Accel-Buffering: no`, 15s keepalive comments) |
| `POST` | `/sessions/:id/turns` | Start an agent turn (`prompt`, optional `model`, `plan_only`). A `prompt` beginning with `!` dispatches a headless bang command instead of invoking the LLM. Returns `409 Conflict` if a turn is already active |
| `POST` | `/sessions/:id/cancel` | Request cooperative cancellation of the currently active turn or goal run |

## Virtual buffer (staged edits)

| Method | Path | Description |
| :--- | :--- | :--- |
| `GET` | `/sessions/:id/buffer` | Dirty file list, unified diff (`buffer_manager.diff_all`) and `stats: { files, additions, deletions }`. Strong SHA-256 `ETag`; matching `If-None-Match` returns `304 Not Modified` with an empty body |
| `POST` | `/sessions/:id/buffer/apply` | Flush staged edits to disk (`paths`, optional `force: true` for baseline conflict override) |
| `POST` | `/sessions/:id/buffer/discard` | Discard staged edits (`paths` or all dirty files) |
| `GET` | `/sessions/:id/buffer/snapshots` | List session `SnapshotStore` metadata (`id`, `label`, `created_at`, `files`) without file contents |
| `POST` | `/sessions/:id/buffer/undo` | Undo the most recent buffer snapshot (`409` while a turn is active) |
| `POST` | `/sessions/:id/buffer/rollback` | Roll back the buffer to a specific `snapshot_id` (`400` invalid ID, `404` unknown, `409` active turn) |
| `GET` | `/sessions/:id/buffer/auto_apply` | Return the session's in-memory `auto_apply` mode (`manual`, `on_test`, `on_finish`, `always`) |
| `POST` | `/sessions/:id/buffer/auto_apply` | Explicitly opt in to `"manual"`, `"on_test"`, `"on_finish"`, or `"always"` for this session only, synchronizing `buffer.auto_apply`, `subagents.auto_apply_buffer` (kept `false` so subagents follow the mode ladder), and `buffer.model_can_apply` (preserving explicit user `false`) in memory without writing `~/.rubik/config.yml` or `.rubik/config.yml`; `422` for invalid modes |

## Quality actions & goals

| Method | Path | Description |
| :--- | :--- | :--- |
| `POST` | `/sessions/:id/quality_actions` | Run an allowlisted `action` (`test`, `lint`, `format`) on optional workspace-confined `paths`; streams sanitized output over SSE (`409` while a turn is active) |
| `GET` | `/sessions/:id/goals` | Return current goal status (`active`, sanitized `goal_state`, `ledger_enabled`) |
| `POST` | `/sessions/:id/goals` | Start an async `goal_mode` run (`goal` or `prompt`, optional `model`, `steps`) on a dedicated worker thread (`202 Accepted`, `422` invalid/blank, `409` if a turn/goal is active) |
| `POST` | `/sessions/:id/goals/cancel` | Request cooperative cancellation of the active goal run |

## Interactive approvals

| Method | Path | Description |
| :--- | :--- | :--- |
| `GET` | `/sessions/:id/approvals` | List pending approval / `ask_user` requests |
| `POST` | `/sessions/:id/approvals/:approval_id` | Resolve (`decision`: `approve` / `deny`, optional `answer`). `404` unknown ID, `409` already resolved |

## Models, subagents & diagnostics

| Method | Path | Description |
| :--- | :--- | :--- |
| `GET` | `/sessions/:id/models` | List configured models/roles and active selection (allowlisted `role`, `provider`, `name` fields only) |
| `POST` | `/sessions/:id/model` | Switch active model/role for the session |
| `GET` | `/sessions/:id/subagents` | Recent subagent lifecycle events (`subagents`) plus live supervisor instances with task, status and result (`live`) |
| `GET` | `/sessions/:id/tasks` | Read-only list of session background tasks and recent log tails (`PayloadSanitizer`-redacted) |
| `GET` | `/sessions/:id/dmesg` | Read-only tail of the session kernel `dmesg` ring (`?limit=`, default 50, max 200; redacted) |

## HTML partials (htmx 4)

Server-rendered HTML fragments live under `/sessions/:id/partials/*` (`Content-Type: text/html; charset=utf-8`,
`Cache-Control: no-store`), leaving all JSON API endpoints above unchanged. Every `POST`/`DELETE` partial action
requires CSRF (`403`), unknown sessions return `404`, and disposed sessions return `410`.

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
| `GET` / `POST` | `/sessions/:id/partials/history`, `POST .../history/:target_id/resume`, `POST .../history/:target_id/activate`, `DELETE .../history/:target_id`, `POST .../sessions/new` | History list with search, OOB count announcement, live-session `activate` reattach (`HX-Redirect: /sessions/:target_id`) vs persisted `resume`, and `HX-Redirect` to `/sessions/:id` |
| `GET` / `POST` | `/sessions/:id/partials/approvals/:approval_id` | Inline approval and `ask_user` card rendering/resolution |
| `GET` / `POST` | `/sessions/:id/partials/quality_actions`; `GET .../goal`; `POST .../goal/cancel` | Quality status/run, goal banner, and cancellation |
| `GET` | `/sessions/:id/partials/subagents`, `/tasks`, `/dmesg` | Review drawer live status and diagnostics panels |

## Bang commands

A `prompt` starting with `!` sent to `POST /sessions/:id/turns` is parsed and dispatched through a headless-safe
`Rubik::REPL::CommandRegistry` / `CommandRunner` before the agent loop runs (no LLM call): `!help`, `!status`,
`!model`, `!diff`, `!buffers`, `!apply`, `!clear`, `!history`, `!subagents`, `!context`, and `!allow-cmd`
(`add|list|remove` operator-only command allowlist entries). Multi-line bang-only blocks run line by line; TTY-only
commands return an explicit unsupported message.

## Tool exposure policy

Web sessions enforce a default-safe tool policy disabling runtime synthesis, service mutation, and REPL command tools
(`synthesize_tool`, `synthesize_command`, `unsynthesize`, `provide_service`, `repair_runtime_service`,
`exec_repl_command`). Opt in locally only via `--allow-unsafe-tools` (or
`Rubik::Web::Server.new(allow_unsafe_tools: true)`); browser requests cannot override this policy.

## SSE event types

Events on `GET /sessions/:id/events` include:

- **Turn lifecycle:** `turn_started`, `chunk`, `chunk_end`, `tool_call`, `tool_result`, `llm_retry`, `turn_finished`,
  `turn_completed`, `turn_cancelled`, `turn_error`
- **Goals:** `goal_started`, `goal_progress`, `goal_ledger_updated`, `goal_completed`, `goal_cancelled`, `goal_failed`,
  `goal_finished`, `goal_suspended`
- **Quality actions:** `quality_action_started`, `quality_action_output`, `quality_action_completed`
- **Buffer & auto-apply:** `buffer_updated`, `auto_apply_failed`
- **Approvals:** `approval_requested`, `approval_resolved`
- **Subagents:** `subagent_completed`, `subagent_error_paused`, `subagent_message_to_parent`, `unit_state_changed`,
  `subagent_budget_exhausted`, `subagent_context_compacted`, `subagent_auto_apply_failed`, `subagent_question`

Periodic `: keepalive` comments every 15s keep connections healthy and detect dead clients. Sensitive keys are redacted
before serialization.

## Status codes

| Code | Meaning |
| :--- | :--- |
| `200` / `201` | Success / resource created |
| `304` | Buffer unchanged (`If-None-Match` matched `ETag`) |
| `400` | Invalid session id or request payload |
| `401` | Missing or invalid remote auth credentials |
| `403` | Invalid `Host` header, missing CSRF token or failed `Origin` check |
| `404` | Unknown session, approval or transcript |
| `409` | Overlapping turn, active-turn conflict (including activating a parked session while the default turn is active), or already-resolved approval |
| `410` | Session has been disposed |
| `413` | Request body exceeds the configured request-size cap (default 1 MiB) |
| `422` | Invalid or blank payload (e.g., blank prompt/goal, malformed snapshot ID, unknown action, path outside workspace, or oversized transcript) |
| `429` | Login throttled after repeated failed auth attempts, or `Too many sessions` when the in-memory cap is reached and all non-default sessions are protected |
| `503` | `Server shutting down` — new sessions/work refused while the server drains |
