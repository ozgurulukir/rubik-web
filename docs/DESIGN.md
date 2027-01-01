# Design Document — rubik-web

Back to [Documentation Index](index.md) | [README](../README.md)

## 1. Overview & Goals

`rubik-web` is a standalone, publishable Ruby gem that provides a local, zero-build Web UI for the `rubik` AI coding
agent runtime.

By living in a separate repository from `rubik`, it keeps the core CLI gem free of web dependencies (Rack, Puma, Roda,
frontend assets) while exercising `rubik`'s programmatic embedding API as a first-class external consumer.

### Design Principles

- **Zero-build frontend:** No Node.js, npm, or asset bundler. All frontend libraries are vendored as static files in
  `public/vendor/`.
- **SSE-first reactivity:** Stream LLM tokens, tool calls, retries, and buffer changes directly from Ruby to the browser
  over Rack 3 `text/event-stream`, consumed through a single htmx 4 `hx-sse:connect` bridge plus minimal native ES modules.
- **Local-first security:** Loopback-only by default, DNS rebinding protection, CSRF protection, and strict workspace
  confinement via `Rubik::Buffer::Manager`.
- **Clean lifecycle:** Every session owns an isolated `Rubik::Runtime::Context` child (`ctx.extend`) with deterministic
  LIFO disposal.

---

## 2. Technology Stack

| Layer | Choice | Rationale |
| :--- | :--- | :--- |
| **Agent Runtime** | `rubik` (`~> 0.28.0`) | Embedded directly in-process via public Ruby API |
| **Web Framework** | **Roda 3** (`~> 3.111`) | Minimal footprint, routing tree, built-in `:streaming`, `:json`, `:render`, `:public`, `:route_csrf` plugins |
| **App Server** | **Puma 8** (`~> 8.2`) | Multi-threaded pure Ruby server; does not install a global `Fiber.set_scheduler`, preserving `Rubik::Concurrency::Boundary` |
| **Security Middleware** | `rack-protection` | `Rack::Protection::HostAuthorization` prevents DNS rebinding attacks against `localhost` |
| **Streaming** | **Rack 3 SSE** (`text/event-stream`) | Native streaming body (`Roda` `:streaming` plugin) bridged from `Orchestrator::Loop#on_step` |
| **UI Reactivity** | **htmx 4 + `hx-sse` + thin ES module bridge** | Zero-build server-rendered ERB partials for discrete UI updates; single `hx-sse:connect` stream with a minimal JS bridge for high-frequency token streaming |
| **Diff Viewer** | **diff2html** (vendored JS + CSS) | Renders `Buffer::Manager#diff_all` unified diffs in GitHub-style side-by-side / unified views |
| **Markdown & Code** | **marked** + **highlight.js** (vendored) | Fast client-side Markdown rendering and syntax highlighting for streamed assistant output |
| **Styling** | Modern CSS (custom properties + Grid/Flexbox) | Clean dark/light theme tokens, zero CSS preprocessor required |

---

## 3. High-Level Architecture

```mermaid
flowchart LR
    Browser["Browser (htmx 4 + hx-sse + ES modules + diff2html + marked/hljs)"]
    Puma["Puma 8 (Multi-threaded)"]
    Roda["Roda 3 App (HostAuth + CSRF + Routes)"]
    SessionMgr["SessionManager (Workspace Lock + Context)"]
    Worker["Turn Worker Thread"]
    Loop["Rubik::Orchestrator::Loop"]
    Buffer["Rubik::Buffer::Manager + SnapshotStore"]
    Queue["Thread::Queue (Bounded)"]

    Browser -- "POST /sessions/:id/turns" --> Puma
    Browser <-- "GET /sessions/:id/events (Rack 3 SSE)" --> Puma
    Puma --> Roda
    Roda --> SessionMgr
    SessionMgr --> Worker
    Worker --> Loop
    Loop -- "on_step(event)" --> Queue
    Queue -- "SSE frames" --> Roda
    Loop --> Buffer
    Roda -- "GET /sessions/:id/buffer\nPOST /sessions/:id/buffer/apply" --> Buffer
```

---

## 4. Core Components

### 4.1 `Rubik::Web::Server` (CLI & Puma Bootstrap)

- Launched via `bin/rubik-web`.
- Defaults: `--host 127.0.0.1`, `--port 4567`, `--root Dir.pwd`; `--open` launches the default browser (`open`,
  `rundll32`, or `xdg-open`) once Puma starts.
- Refuses non-loopback `--host` unless `--allow-remote` and an auth token (`--token` or `RUBIK_WEB_TOKEN`) are
  explicitly configured.
- When a token is present, wraps the app in `BrowserAuth` (Bearer token or HMAC-signed, expiring `HttpOnly`
  `rubik_web_auth` cookie from the CSRF-guarded `/auth` login form, `SameSite=Strict`, `Secure` on HTTPS) and
  `Rack::Protection::HostAuthorization` so the login page is protected too. Permitted hosts are the loopback hosts plus,
  for wildcard binds (`0.0.0.0`, `::`, `[::]`), local non-loopback interface addresses from `Socket.ip_address_list` and
  the configured host.
- Registers `INT`/`TERM` traps to dispose all active sessions (`Runtime::Manager#dispose!`) before Puma exits.

### 4.2 `Rubik::Web::App < Roda`

- Plugins: `:default_headers`, `:sessions`, `:route_csrf`, `:streaming`, `:all_verbs`, `:json`, `:json_parser`,
  `:public`, `:halt`, `:error_handler`.
- Middleware: `Rack::Protection::HostAuthorization` allowing `localhost`, `127.0.0.1`, `[::1]`, `::1` (plus local
  interface hosts when `--allow-remote` is used).
- Route groups (full reference in [docs/api.md](api.md)):
  - `GET /`, `GET /sessions/:id`, `GET /workspaces/:workspace_id/sessions/:id`, `GET /health` — Main workspace UI shell (ERB) with explicit URL addressing and health check.
  - `GET /sessions`, `POST /sessions`, `GET /sessions/:id/status`, `GET /sessions/:id/transcript`,
    `POST /sessions/:id/resume`, `POST /sessions/:id/activate`, `DELETE /sessions/:id` — Session history listing,
    creating a fresh session, activating/reattaching a live parked session, JSON status snapshot, transcript viewing,
    session resume, and deletion.
  - `GET /sessions/:id/events` — Rack 3 SSE stream (`Content-Type: text/event-stream`, `Cache-Control: no-cache`,
    `X-Accel-Buffering: no`).
  - `POST /sessions/:id/turns`, `POST /sessions/:id/cancel` — Start or cancel an agent turn (`409 Conflict` on
    overlapping turns).
  - `GET /sessions/:id/buffer`, `POST /sessions/:id/buffer/apply`, `POST /sessions/:id/buffer/discard` — Inspect, apply
    (with conflict detection), or discard staged edits.
  - `GET /sessions/:id/approvals`, `POST /sessions/:id/approvals/:approval_id` — List and resolve pending interactive
    approval / `ask_user` prompts.
  - `GET /sessions/:id/models`, `POST /sessions/:id/model` — List and switch configured models/roles.
  - `GET /sessions/:id/subagents` — Live subagent activity snapshot.

### 4.3 `Rubik::Web::Session` & `SessionManager`

- Each session binds to a workspace `root_dir` and owns:
  - `Rubik::Runtime::Manager` (or child `ctx.extend`)
  - `Rubik::Config` (at boot, overrides `buffer.auto_apply: "manual"`, `subagents.auto_apply_buffer: false`, and
    `buffer.model_can_apply: false` in the in-memory session layer without modifying `~/.rubik/config.yml` or
    `.rubik/config.yml`; preserves explicit user `buffer.model_can_apply: false`, and keeps UI auto-apply changes synchronized
    across both the main loop and subagents)
  - `Rubik::Buffer::Manager` with `Rubik::Buffer::SnapshotStore` attached
  - `Rubik::Context::Index`
  - `Rubik::Tools::Registry.build_default(...)` followed by `Rubik::Web::ToolPolicy.apply!` (default-safe tool exposure;
    see [TOOL_POLICY.md](TOOL_POLICY.md))
  - `Rubik::LLM::Router`
  - Minimal `Shell` facade passed explicitly to `Rubik::Orchestrator::Loop` (never touching `Rubik.current_shell`),
    carrying the headless `CommandRegistry` / `CommandRunner` for bang commands
  - `Mutex` guarding turn execution and buffer mutations
- Disposal (`session.dispose!`) unsubscribes `EventBus` listeners, cancels any active turn, and calls
  `runtime_manager.dispose!`.

### 4.4 SSE Event Bridge (`on_step` → Rack 3 SSE)

Note: `Rubik::LLM::SSEParser` is for parsing *inbound* HTTP streams from LLM providers; `rubik-web` does not need to
call it directly. Instead:

1. `Loop.new(..., on_step: ->(ev) { broadcaster.publish(ev) })` captures all step events (`:chunk`, `:chunk_end`,
   `:tool_call`, `:tool_result`, `:llm_retry`, `:malformed_tool_args`, etc.).
2. `EventBus` subscriptions (`TURN_FINISHED`, `SUBAGENT_COMPLETED`, `SUBAGENT_ERROR_PAUSED`, etc.) feed into the same
   session broadcaster.
3. The browser's single `#sse-bridge` (`hx-sse:connect`, `fetch()` ReadableStream) subscribes to the broadcaster via
   a per-client `Thread::Queue` and formats events as JSON SSE frames (`event: ...`, `data: {...}`, `\n\n`).
4. Periodic `:keepalive` comments (`: keepalive\n\n`) every 15s keep connections healthy and detect dead clients
   quickly.

### 4.5 Session Parking, Eviction Protection & Disposal

`SessionManager` keeps at most `MAX_SESSIONS = 16` live `Session` instances in memory. Switching the default session
(`SessionManager#activate` / `create_and_activate`, reached via `POST /sessions`, `POST /sessions/:id/activate`,
`POST /sessions/:id/resume`, and the history `activate`/`resume` partials) never disposes the previous session: it
becomes **parked**, retaining its conversation history, event bus, SSE broadcaster, approval broker, and staged
`Rubik::Buffer::Manager` edits until explicit deletion, eviction, or disposal. `GET /sessions` marks live (reattachable)
entries with `active: true, live: true` and embeds their `status` snapshot; persisted-only entries carry `live: false`
and no `status`.

- **Eviction protection (#93):** at capacity, only the least-recently-used **idle non-default** session is evicted. A
  parked session is `busy` — and therefore not an LRU candidate — if `Session#turn_active?` is true or if any live
  running-work count from `Session#status` is positive (`running_subagents`, `running_tasks`, `pending_approvals`;
  see [api.md](api.md)). Protection and the status surface share `Session#status` as their single source of truth, so
  a busy parked session never reports zero work while its subagents, tasks, or approvals are still in flight. If every
  non-default candidate is protected, capacity raises `SessionManager::SessionLimitError` → `429 Too many sessions`;
  a victim that becomes busy between selection and disposal is restored as MRU and skipped.
- **Live reattach (#95):** `POST /sessions/:id/activate` switches the default pointer to an existing live parked session
  under the manager lock without booting a copy or disposing other sessions, so conversations, SSE broadcasters, and
  staged buffers stay intact (`reattached: true`). Persisted/evicted/unknown ids are not reattachable (`404`) and use
  the fresh-copy resume path instead; disposed ids return `410`, an active default turn returns `409`, and missing CSRF
  returns `403`.
- **Truthful UI warning (#94):** the sidebar shows the parked-work warning only when the active session has running work
  or pending approvals. It states that busy conversations are protected from the 16-session LRU limit (only idle ones
  are evicted), staged changes stay with the parked conversation, and deleting that conversation cancels its parked
  work.
- **Upstream disposal consequence:** parking does not suspend in-flight work. Subagents/tasks keep running invisibly
  in the parked session and pending approvals keep waiting; disposal rather than parking is what ends them. Upstream
  `rubik` terminates background tasks via `TaskManager#dispose` / `kill_all` → `kill` → `Rubik::Platform.kill_tree` on
  each task's pid, and unwinds subagents via `Supervisor#shutdown_all` (registered on the session context's dispose
  hook), which stops the auto-resume reaper and runs best-effort LIFO `kill`/`cleanup` on each instance. `Instance#kill`
  uses `Thread#kill` plus context cleanup and gives **no thread-join guarantee** for subagent worker threads;
  rubik-web's own `SessionDisposal` serializes teardown and bounds its turn-worker join to 10s
  (`DISPOSE_WORKER_TIMEOUT`). Eviction protection exists precisely because disposal cannot be assumed to finish parked
  subagent work cleanly.
- **Deferred / not recommended:** mid-turn detach (moving an active turn between sessions) and multi-session concurrent
  execution (running several active turns at once) remain out of scope and are not recommended; each workspace session
  is serialized by its turn mutex, and only the default session drives a turn.

---

## 5. Frontend Design (Zero-Build)

### Layout (3-Pane Workspace)

See [.interface-design/system.md](../.interface-design/system.md) for the authoritative UI tokens, palette, typography,
and component measurements.

1. **Left Sidebar (Collapsible):** Brand header, **New conversation** action (`POST /sessions`), workspace badge,
   conversation history list, staged buffer file shortcuts, and contextual subagent activity.
2. **Center Stream (Primary):** Chat/turn timeline (`740px` reading measure) with streamed Markdown (`marked` +
   `highlight.js` with copyable code headers), compact expandable tool-call activity rows, inline approval cards, smart
   auto-scroll, and a unified composer dock (inline model/role selector, read-only **Plan** mode toggle, and Send/Stop
   controls).
3. **Right Drawer (Staged Changes):**
   - `diff2html` viewer for `buffer_manager.diff_all` (Unified / Split toggle) with per-file **Apply** / **Discard**
     controls, **Apply All** / **Discard**, and baseline conflict resolution.

### Vendored Assets (`public/vendor/`)

- `htmx.min.js` + `hx-sse.min.js`
- `diff2html.min.js` + `diff2html.min.css`
- `marked.min.js`
- `highlight.min.js` + `github-dark.min.css` (or theme CSS)

All assets are pinned with version comments and loaded locally from `/vendor/...` (zero external network calls).

### App Assets (`public/app.js`, `public/app.css`)

Thin entry points only: `app.js` is a native ES module (`<script type="module">`) importing feature modules from
`public/js/` (timeline, buffer, events/SSE, sessions, subagents, palette, composer, …), and `app.css` `@import`s themed
sheets from `public/css/` in cascade order. The browser resolves both graphs directly over HTTP — no bundler,
transpiler, or Node step — keeping the zero-build invariant. Vendored UMD libraries stay classic scripts ahead of the
module entry so their globals (`marked`, `hljs`, `Diff2Html`, `htmx`) are ready when modules execute. Because
sub-imports cannot carry the entry files' `?v=` cache-busting token, static assets are served with
`Cache-Control: public, max-age=0, must-revalidate`.

### Partial & htmx 4 Conventions

Server-rendered HTML fragments live under `views/partials/_<name>.erb`, are built through `PartialPresenters` (reusing
existing services so redaction and path confinement stay SSOT), and are served under `/sessions/:id/partials/*` with
`Content-Type: text/html; charset=utf-8` and `Cache-Control: no-store`. Existing JSON routes remain unchanged alongside
partial endpoints.

- **Escaping & redaction:** Every interpolated value in an ERB partial must pass through `h(...)` (`Rack::Utils.escape_html`).
  Error messages emitted in `HX-Trigger` headers pass through `PayloadSanitizer.redact_text` and control-character
  stripping, encoded with `JSON.generate(..., ascii_only: true)`.
- **Strict CSP rules:** Keep `<meta name="htmx-config" content="includeIndicatorCSS:false">` and omit `hx-csp.min.js`
  (nonce-free CSP has no `'unsafe-eval'` or `'unsafe-inline'`). Templates must never use `hx-on:*`, `js:` expressions
  in `hx-vals`/`hx-confirm`, `javascript:` URLs, JS filters in `hx-trigger`, inline `style=`, or inline `<script>`.
- **Verified htmx 4.0.2 attributes:**
  - Use `hx-disable="this"` on buttons (not htmx 2's `hx-disabled-elt`) and `hx-disable="find button[type=submit]"` on
    `<form>` elements so submit controls actually disable during requests.
  - Use `hx-sync="this:replace"` or `hx-sync="#container:replace"` to supersede in-flight requests instead of manual
    `AbortController` + sequence counters; use `hx-sync="this:queue last"` (space-separated in htmx 4) on containers
    whose child buttons issue mutations (e.g., `#buffer-recovery`) so background SSE refreshes queue behind an
    in-flight POST instead of aborting it and dropping its `HX-Trigger` toast.
  - Use `hx-include="#selector"` to send form control values on button actions (e.g., snapshot rollback).
  - Use `hx-swap-oob="true"` (defaults to `outerHTML` in htmx 4) for sibling summary/badge updates inside list partials.
  - Use `implicitInheritance: false` (htmx 4 default): declare `hx-*` attributes directly on each issuing element.
- **Global lifecycle hooks (`public/js/htmx_lifecycle.js`):**
  - `htmx:config:request` attaches `X-CSRF-Token` to same-origin requests via `ev.detail.ctx.request.headers`.
  - `htmx:before:request` skips `every` background polls when `document.hidden`, and skips `#dmesg-list` background
    refreshes (`load`, `every`, `rubik:refresh-status`) while the diagnostics tab is closed, while `visibilitychange`
    triggers `rubik:refresh-status`.
  - `htmx:before:swap` prevents non-HTML error responses (`status >= 400` without `text/html`, such as empty `403` CSRF
    failures or JSON `404`/`410` errors) from wiping live panels, shows a generic error toast, and refreshes
    `#buffer-recovery` on non-GET `403`/`5xx` failures so controls revert to server truth. Intentional `404`/`409`/`422`
    HTML partials still swap so controls revert cleanly to server state.
  - Server `HX-Trigger` JSON headers bridge side effects to existing modules via `rubik:toast` (allowlisted kinds),
    `rubik:buffer-refresh`, `rubik:buffer-state`, `rubik:tasks-updated`, `rubik:subagents-updated`,
    `rubik:model-switched`, `rubik:turn-accepted`, `rubik:turn-rejected`, `rubik:turn-cancel-result`,
    `rubik:quality-completed`, and `rubik:refresh-*` panel-refresh events.
- **Session disposal & CSRF:** Every `GET` partial returns `404` for unknown sessions and `410` for disposed sessions.
  Every `POST` partial action runs behind Roda `check_csrf!` (`403` on missing/invalid token) and returns `410` for
  disposed sessions.
- **SSE connection limit (hybrid architecture):** Browsers cap HTTP/1.1 connections per origin (typically 6).
  Every workspace page renders exactly **one** `#sse-bridge` element inside `#app` carrying
  `hx-sse:connect="/sessions/:id/events"` (`fetch()` ReadableStream under the hood, with built-in exponential backoff,
  jitter, and `pauseOnBackground: true`). Zero `window.EventSource` instances are opened.
  - Discrete UI events (`buffer_updated`, `goal_*`, `subagent_*`, `unit_state_changed`) trigger declarative htmx partial
    refreshes via `hx-trigger="<event> from:document"` (guarded by `hx-sync="this:queue last"`).
  - `public/js/events.js` listens on `#sse-bridge` via `htmx:sse:after:message` strictly as a thin bridge:
    high-frequency `chunk` / `chunk_end` frames feed `timeline.js`'s `rAF`-throttled Markdown renderer directly, while
    tool cards, messages, transcripts, approvals, and model menus render through ERB partials under
    `/sessions/:id/partials/*`.
  - Switching workspaces/sessions updates `#app[data-workspace-id][data-session-id]` (using a deterministic 12-char
    SHA-256 prefix of `File.realpath(root_dir)` as `workspace_id`). When `#app` is replaced via htmx swap,
    `htmx:before:cleanup` cancels and aborts the previous `#sse-bridge` stream and poll timers before opening the new
    one, while `registerSwapHandler` resets transient state and re-binds DOM widgets cleanly.
  - **Follow-up for multi-tab concurrency:** If many browser tabs or workspaces remain open concurrently against a single
    Puma process, consider multiplexing SSE across sessions over one shared stream and/or increasing Puma's thread pool
    sizing (each open SSE tab holds one Puma request thread).

---

## 6. Upstream `rubik` API Enhancements

`rubik-web` runs on `rubik ~> 0.28.0` without monkey-patching internals. Missing embedder contracts are tracked via the
Upstream API Gap Issue Workflow in [AGENTS.md](../AGENTS.md):

1. Cooperative cancellation token for `Rubik::Orchestrator::Loop#run` — upstream `ozgurulukir/rubik#1252`, follow-up
   `ozgurulukir/rubik-web#1` (resolved).
2. UI-agnostic interactive approval / `ask_user` callback for non-TTY hosts — upstream `ozgurulukir/rubik#1253`,
   follow-up `ozgurulukir/rubik-web#2` (resolved).
3. Documented/frozen `on_step` event vocabulary and optional `Rubik::Host` convenience factory for future embedder
   ergonomics.
4. UI-agnostic embedder Shell contract for post-apply context sync (`sync_context_and_ast`, `Rubik::ShellSync`) —
   upstream `ozgurulukir/rubik#1276`, follow-up `ozgurulukir/rubik-web#11` (resolved in `rubik 0.25.0`).
5. `UI_APPROVAL` routing for built-in tool security approvals (`ApprovalBroker.ui_approval_callback`,
   `ApprovalFlow`) — upstream `ozgurulukir/rubik#1255`, follow-up `ozgurulukir/rubik-web#4`
   (resolved in `rubik 0.25.0`).
6. UI-agnostic bang-command registry / runner (`Rubik::REPL::CommandRegistry`, `CommandRunner`) — upstream
   `ozgurulukir/rubik#1257` (shipped in `rubik 0.25.0`), follow-up `ozgurulukir/rubik-web#10`
   (resolved in `rubik 0.25.0`). `HeadlessCommands` registers headless-safe commands against rubik-web's own services,
   marks TTY-only names `interactive: true` so `CommandRunner` returns `:unsupported`, and `SessionBangCommands`
   intercepts `!` input (including multi-line bang blocks) before `Loop#run`, publishing the captured output through
   the normal `turn_completed` SSE path; `BufferService#apply_under_lock` reuses the `buffer_updated` broadcast.
7. Inherited `REQUIRES` resolution for `BaseTool` subclasses so LSP tools hide when `LSP_MANAGER` is absent —
   upstream `ozgurulukir/rubik#1293` (fixed by `ozgurulukir/rubik#1297` in `rubik 0.26.0`), follow-up
   `ozgurulukir/rubik-web#22` (resolved; regression tests active in `test/test_tool_policy.rb`).
