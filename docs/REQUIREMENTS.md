# Project Requirements — rubik-web

Back to [Documentation Index](index.md) | [README](../README.md)

## 1. Objective

Deliver a lightweight, installable Ruby gem (`rubik-web`) that exposes a modern, local-first Web UI for the `rubik`
coding agent without adding web/frontend dependencies to the core `rubik` repository and without requiring any
JavaScript build toolchain.

---

## 2. Functional Requirements

### FR-1: CLI & Server Launch

- `rubik-web` executable launches a Puma 8 server hosting the Roda 3 application.
- Supports `--root <dir>` (default: `Dir.pwd`), `--port <num>` (default: `4567`), `--host <addr>` (default:
  `127.0.0.1`), and `--open` (optional browser launch).

### FR-2: Interactive Chat & Real-Time Streaming

- User can submit prompts to the active workspace session.
- Assistant text streams token-by-token to the browser over Rack 3 SSE (`text/event-stream`).
- Streamed Markdown renders cleanly with syntax-highlighted code blocks.
- Tool calls and tool results appear in real time as collapsible cards showing tool name, arguments, status, and output.
- LLM retry notices and errors surface clearly in the timeline without freezing the UI.

### FR-3: Turn Control & Cancellation

- Only one active turn runs per workspace session at a time (concurrent submit returns `409 Conflict`).
- User can cancel an in-flight turn from the UI; the UI returns to idle state cleanly.

### FR-4: Virtual Buffer Inspection & Apply/Discard

- UI displays the list of dirty files staged in `Rubik::Buffer::Manager`.
- Clicking a file (or opening the Diff view) renders unified/side-by-side diffs via `diff2html`.
- User can explicitly **Apply** (all or selected files) or **Discard** staged changes.
- Baseline hash conflicts from `buffer_manager.apply!` are surfaced clearly with an overwrite/cancel choice.

### FR-5: Session & Model Visibility

- Displays active workspace path, active model/role from `Rubik::Config`, and token usage per turn.
- Preserves conversation history across turns within a session.

### FR-6: Interactive Approvals (Phase 2)

- When a tool or security guard requires user confirmation, the UI displays an inline Approve/Deny prompt instead of
  blocking on TTY stdin.

---

## 3. Non-Functional Requirements

### NFR-1: Zero-Build & Offline-Capable

- Zero Node.js/npm/bundler dependencies at development, build, or runtime.
- All frontend assets are vendored inside the gem (`public/vendor/`).

### NFR-2: Security

- Binds to `127.0.0.1` by default.
- Enforces `Host` header validation (`Rack::Protection::HostAuthorization`) to prevent DNS rebinding.
- Enforces CSRF validation on all state-mutating endpoints.
- Never leaks API keys or secrets into HTML, JSON, SSE streams, or logs.

### NFR-3: Compatibility & Footprint

- Requires Ruby `>= 3.4.0` (matching `rubik`).
- Compatible with Linux, macOS, and Windows.
- Clean thread and `Runtime::Context` disposal on session close and server shutdown.

---

## 4. Delivery Phases

### Phase 1 — MVP (End-to-End Streaming + Buffer Diff)

- Gem skeleton (`rubik-web.gemspec`, `bin/rubik-web`, Roda 3 + Puma 8 bootstrap, HostAuthorization + CSRF).
- `Session` & `SessionManager` embedding `Rubik::Config`, `Buffer::Manager` (+ `SnapshotStore`), `Tools::Registry`,
  `LLM::Router`, and `Orchestrator::Loop`.
- Rack 3 SSE endpoint bridging `on_step` → browser (originally `EventSource`, migrated to htmx 4 `hx-sse` in `0.6.0`).
- 3-pane UI with streamed Markdown (`marked` + `highlight.js`), tool cards, and `diff2html` buffer Apply/Discard.
- Automated `rack-test` suite with a scripted `Rubik::LLM::BaseProvider`.

### Phase 2 — Control, Approvals & History

- Clean turn cancellation (`POST /sessions/:id/cancel`).
- Non-TTY interactive approval / `ask_user` bridge.
- Persistent session/transcript browsing (`rubik/session`, `rubik/transcript`).
- Model/role switching from the UI.

### Phase 3 — Subagents & Polish

- Live subagent activity panel subscribed to `Rubik::EventBus`.
- Keyboard shortcuts, dark/light theme toggle, and gem release automation.

---

## 5. MVP Acceptance Criteria

- [x] `bundle exec bin/rubik-web --root <dir>` starts cleanly on `127.0.0.1:4567` with zero external CDN requests.
- [x] Submitting a prompt streams assistant tokens and tool calls live over SSE.
- [x] File edits made by the agent appear in the `diff2html` panel without touching disk until the user clicks
      **Apply**.
- [x] Clicking **Apply** writes atomically to disk and clears the dirty list; **Discard** reverts staged edits.
- [x] Requests with a spoofed `Host` header are rejected (`403`).
- [x] `POST` requests without a valid CSRF token are rejected (`403`).
- [x] `bundle exec rake test` passes offline using a scripted provider double.
