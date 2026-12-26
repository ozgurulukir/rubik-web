# Design Document — rubik-web

## 1. Overview & Goals

`rubik-web` is a standalone, publishable Ruby gem that provides a local, zero-build Web UI for the `rubik` AI coding agent runtime.

By living in a separate repository from `rubik`, it keeps the core CLI gem free of web dependencies (Rack, Puma, Roda, frontend assets) while exercising `rubik`'s programmatic embedding API as a first-class external consumer.

### Design Principles
- **Zero-build frontend:** No Node.js, npm, or asset bundler. All frontend libraries are vendored as static files in `public/vendor/`.
- **SSE-first reactivity:** Stream LLM tokens, tool calls, retries, and buffer changes directly from Ruby to the browser over Rack 3 `text/event-stream` using Datastar.
- **Local-first security:** Loopback-only by default, DNS rebinding protection, CSRF protection, and strict workspace confinement via `Rubik::Buffer::Manager`.
- **Clean lifecycle:** Every session owns an isolated `Rubik::Runtime::Context` child (`ctx.extend`) with deterministic LIFO disposal.

---

## 2. Technology Stack

| Layer | Choice | Rationale |
| :--- | :--- | :--- |
| **Agent Runtime** | `rubik` (`>= 0.22`) | Embedded directly in-process via public Ruby API |
| **Web Framework** | **Roda 3** (`~> 3.111`) | Minimal footprint, routing tree, built-in `:streaming`, `:json`, `:render`, `:public`, `:route_csrf` plugins |
| **App Server** | **Puma 8** (`~> 8.2`) | Multi-threaded pure Ruby server; does not install a global `Fiber.set_scheduler`, preserving `Rubik::Concurrency::Boundary` |
| **Security Middleware** | `rack-protection` | `Rack::Protection::HostAuthorization` prevents DNS rebinding attacks against `localhost` |
| **Streaming** | **Rack 3 SSE** (`text/event-stream`) | Native streaming body (`Roda` `:streaming` plugin) bridged from `Orchestrator::Loop#on_step` |
| **UI Reactivity** | **Datastar** (vendored ESM) | SSE-first DOM patching and reactive signals with zero build step |
| **Diff Viewer** | **diff2html** (vendored JS + CSS) | Renders `Buffer::Manager#diff_all` unified diffs in GitHub-style side-by-side / unified views |
| **Markdown & Code** | **marked** + **highlight.js** (vendored) | Fast client-side Markdown rendering and syntax highlighting for streamed assistant output |
| **Styling** | Modern CSS (custom properties + Grid/Flexbox) | Clean dark/light theme tokens, zero CSS preprocessor required |

---

## 3. High-Level Architecture

```mermaid
flowchart LR
    Browser["Browser (Datastar + diff2html + marked/hljs)"]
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
    Roda -- "GET /sessions/:id/diff\nPOST /sessions/:id/apply" --> Buffer
```

---

## 4. Core Components

### 4.1 `Rubik::Web::Server` (CLI & Puma Bootstrap)
- Launched via `bin/rubik-web`.
- Defaults: `--host 127.0.0.1`, `--port 4567`, `--root Dir.pwd`.
- Refuses non-loopback `--host` unless `--allow-remote` and an auth token are explicitly configured.
- Registers `INT`/`TERM` traps to dispose all active sessions (`Runtime::Manager#dispose!`) before Puma exits.

### 4.2 `Rubik::Web::App < Roda`
- Plugins: `:streaming`, `:json`, `:json_parser`, `:render`, `:public`, `:route_csrf`, `:error_handler`, `:halt`.
- Middleware: `Rack::Protection::HostAuthorization` allowing `localhost`, `127.0.0.1`, `[::1]`.
- Route groups:
  - `GET /` — Main workspace UI shell (ERB).
  - `GET /sessions/:id/events` — Rack 3 SSE stream (`Content-Type: text/event-stream`, `Cache-Control: no-cache`, `X-Accel-Buffering: no`).
  - `POST /sessions/:id/turns` — Enqueue a user prompt; starts a background turn worker if idle (returns `409 Conflict` if a turn is already active).
  - `POST /sessions/:id/cancel` — Signals cancellation to the active turn worker.
  - `GET /sessions/:id/buffer` — Lists dirty files and unified diffs (`buffer_manager.diff_all`).
  - `POST /sessions/:id/buffer/apply` — Flushes staged edits to disk (`buffer_manager.apply!`), returning conflict details if any.
  - `POST /sessions/:id/buffer/discard` — Discards staged edits for selected or all files.
  - `POST /sessions/:id/approvals/:approval_id` — Resolves a pending interactive approval / user question.

### 4.3 `Rubik::Web::Session` & `SessionManager`
- Each session binds to a workspace `root_dir` and owns:
  - `Rubik::Runtime::Manager` (or child `ctx.extend`)
  - `Rubik::Config`
  - `Rubik::Buffer::Manager` with `Rubik::Buffer::SnapshotStore` attached
  - `Rubik::Context::Index`
  - `Rubik::Tools::Registry.build_default(...)`
  - `Rubik::LLM::Router`
  - Minimal `Shell` facade passed explicitly to `Rubik::Orchestrator::Loop` (never touching `Rubik.current_shell`)
  - `Mutex` guarding turn execution and buffer mutations
- Disposal (`session.dispose!`) unsubscribes `EventBus` listeners, cancels any active turn, and calls `runtime_manager.dispose!`.

### 4.4 SSE Event Bridge (`on_step` → Rack 3 SSE)
Note: `Rubik::LLM::SSEParser` is for parsing *inbound* HTTP streams from LLM providers; `rubik-web` does not need to call it directly. Instead:
1. `Loop.new(..., on_step: ->(ev) { broadcaster.publish(ev) })` captures all step events (`:chunk`, `:chunk_end`, `:tool_call`, `:tool_result`, `:llm_retry`, `:malformed_tool_args`, etc.).
2. `EventBus` subscriptions (`TURN_FINISHED`, `SUBAGENT_COMPLETED`, `SUBAGENT_ERROR_PAUSED`, etc.) feed into the same session broadcaster.
3. Each connected browser `EventSource` subscribes to the broadcaster via a per-client `Thread::Queue` and formats events as Datastar-compatible SSE frames (`event: ...`, `data: ...`, `\n\n`).
4. Periodic `:keepalive` comments (`: keepalive\n\n`) every 15s keep connections healthy and detect dead clients quickly.

---

## 5. Frontend Design (Zero-Build)

### Layout (3-Pane Workspace)
1. **Left Sidebar:** Workspace info, active model/role selector, dirty buffer file list with status badges, session controls.
2. **Center Stream (Primary):** Chat/turn timeline with streamed Markdown (`marked` + `highlight.js`), collapsible tool-call cards (arguments + output + duration), retry/status notices, and prompt composer with Stop/Cancel button.
3. **Right Drawer / Tab (Diff & Approvals):**
   - `diff2html` viewer for `buffer_manager.diff_all` (unified / side-by-side toggle) with **Apply All**, **Apply Selected**, and **Discard** actions.
   - Inline approval cards when a tool requests user confirmation.

### Vendored Assets (`public/vendor/`)
- `datastar.js`
- `diff2html.min.js` + `diff2html.min.css`
- `marked.min.js`
- `highlight.min.js` + `github-dark.min.css` (or theme CSS)

All assets are pinned with version comments and loaded locally from `/vendor/...` (zero external network calls).

---

## 6. Upstream `rubik` API Enhancements (Incremental)

`rubik-web` can start immediately on `rubik >= 0.22`, and as needed we can upstream small, UI-agnostic improvements into `rubik`:
1. Documented/frozen `on_step` event vocabulary in `docs/reference/api.md`.
2. First-class cancellation token for `Orchestrator::Loop#run`.
3. Pluggable interactive approval / `ask_user` callback so non-TTY hosts never block on stdin.
4. Optional `Rubik::Host` convenience factory to reduce embedder wiring boilerplate.
