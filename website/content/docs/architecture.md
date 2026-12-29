---
title: "Architecture & Security Model"
order: 2
category: "Reference"
description: "How rubik-web embeds the Rubik runtime: technology stack, SSE bridge, concurrency, disposal, security boundaries and vendored assets."
---

# Architecture & Security Model

## Goals

`rubik-web` lives in a separate gem so the core `rubik` CLI stays free of web dependencies (Rack, Puma, Roda, frontend
assets) while exercising Rubik's programmatic embedding API as a first-class external consumer.

Design principles: **zero-build frontend**, **SSE-first reactivity**, **local-first security**, and **clean lifecycle**.

## Technology stack

| Layer | Choice | Rationale |
| :--- | :--- | :--- |
| Agent runtime | `rubik >= 0.26.0` | Embedded in-process via its public Ruby API |
| Web framework | Roda 3 (`~> 3.111`) | Small footprint; `:streaming`, `:json`, `:render`, `:public`, `:route_csrf` plugins |
| App server | Puma 8 (`~> 8.2`) | Multi-threaded pure Ruby; does not install a global `Fiber.set_scheduler`, preserving `Rubik::Concurrency::Boundary` |
| Security | `rack-protection ~> 4.1` | `HostAuthorization` prevents DNS rebinding against `localhost` |
| Streaming | Rack 3 SSE (`text/event-stream`) | Native streaming body bridged from `Orchestrator::Loop#on_step` |
| UI reactivity | htmx 4 + `hx-sse` + thin ES module bridge | Zero-build ERB partials for discrete UI updates; single `hx-sse:connect` stream with a minimal JS bridge for token streaming |
| Diff viewer | diff2html | Renders `Buffer::Manager#diff_all` in unified / side-by-side views |
| Markdown | marked + highlight.js | Client-side rendering and syntax highlighting of streamed output |
| Styling | Modern CSS custom properties | Dark/light theme tokens; no CSS preprocessor |

```text
Browser (ES modules + diff2html + marked/hljs)
   |  POST /sessions/:id/turns                ^  GET /sessions/:id/events (Rack 3 SSE)
   v                                          |
Puma 8 (multi-threaded) -> Roda 3 (HostAuth + CSRF + routes)
   |                                          ^
   v                                          | SSE frames
SessionManager (workspace mutex + Runtime::Context)
   |                                          ^
   v                                     Thread::Queue (bounded)
Turn worker thread -> Rubik::Orchestrator::Loop -- on_step(event) -->+
   |                                          |
   +--> Rubik::Buffer::Manager + SnapshotStore
```

## Core components

- **`Rubik::Web::Server`** — CLI bootstrap (`bin/rubik-web`), `BrowserAuth` + `HostAuthorization` wiring, `--open`
  browser launch, and `INT`/`TERM` traps that dispose sessions before Puma exits.
- **`Rubik::Web::App < Roda`** — plugins `:default_headers`, `:sessions`, `:route_csrf`, `:streaming`, `:all_verbs`,
  `:json`, `:json_parser`, `:public`, `:halt`, `:error_handler`; route groups documented in the
  [API Reference](../api/).
- **`Session` / `SessionManager`** — each session owns a `Rubik::Runtime::Manager` child (`ctx.extend`), `Rubik::Config`,
  `Rubik::Buffer::Manager` with `SnapshotStore`, `Rubik::Context::Index`, `Rubik::Tools::Registry.build_default`,
  `Rubik::LLM::Router`, a minimal explicit `Shell` facade, and a `Mutex` guarding turns and buffer mutations.
- **SSE bridge & multi-workspace addressing** — `Loop.new(..., on_step: ->(ev) { broadcaster.publish(ev) })` plus
  `EventBus` subscriptions feed a session broadcaster. Each tab opens a single `#sse-bridge` `hx-sse:connect` stream
  (`fetch()` ReadableStream) backed by a bounded per-client `Thread::Queue` with 15s keepalive comments and clean
  disconnect handling (`IOError` / `Errno::EPIPE`). Discrete events (`buffer_updated`, `goal_*`, `subagent_*`,
  `unit_state_changed`) trigger declarative htmx partial refreshes, while a thin JS bridge (`public/js/events.js`) feeds
  `chunk` / `chunk_end` frames directly into `timeline.js`. Workspaces and sessions are addressed at `/sessions/:id` and
  `/workspaces/:workspace_id/sessions/:id` using a deterministic 12-char SHA-256 `workspace_id`.
- **Session boot, coeffects & execution modules** — `SessionBoot`, `SessionCoeffects`, `WorkspaceWarmup`,
  `SessionContextWindow`, `SessionTurnExecution`, `SessionGoals`, `SessionResourceRoutes`, `ToolPolicy`,
  `QualityActionService`, `DiagnosticsService`, `ApprovalBroker`, `SubagentTracker`, `SubagentNoticeRouter` and
  `PayloadSanitizer` isolate responsibilities while keeping the app monolithic and pure Ruby. Each session wires
  `DMESG`, `TASK_MANAGER`, `IndexService`/`ASTService`, `SKILL_MANAGER`, `STORAGE_STORE`, `Vakanuvis`, `Pruner`, and
  opt-in dormant `LSP`/`MCP` on its own `Runtime::Context`, and provides `GOAL_STATE`/`GOAL_LEDGER` only for active
  goal runs (revoking `GOAL_LEDGER` via `Runtime::Manager#unprovide` on completion, failure, or cancellation).

## Concurrency & disposal invariants

- Thread-based server only: never install a global `Fiber.set_scheduler`.
- No ambient globals: never read or mutate `Rubik.current_shell`, `Rubik.runtime_manager` or `Rubik.runtime`; pass an
  explicit per-session `Shell` facade and `Runtime::Context`.
- A single `Buffer::Manager` and `Orchestrator::Loop` are never mutated concurrently by overlapping requests; a
  workspace mutex and single-active-turn lock serialize access.
- Every session-scoped resource (EventBus subscriptions, turn worker threads, child runtime contexts) registers its
  inverse via `ctx.on_dispose` so closing a session or stopping the server drains cleanly.

## Security boundaries

| Boundary | Enforcement |
| :--- | :--- |
| Loopback only by default | `127.0.0.1`; non-loopback requires `--allow-remote` **and** a token |
| Remote browser auth | Bearer token or HMAC-signed expiring `HttpOnly` cookie from CSRF-guarded `/auth` |
| DNS rebinding | `Rack::Protection::HostAuthorization` on every request |
| CSRF | Roda `route_csrf` on all `POST` / `DELETE` endpoints |
| Secret hygiene | `PayloadSanitizer` strips sensitive keys and redacts secret-shaped text before tracker/SSE serialization; model endpoints use an allowlist |
| Workspace confinement | All file/diff/apply operations go through `Rubik::Buffer::Manager` path sanitization |
| Virtual buffer gate | Staged edits require explicit user **Apply**; no automatic disk writes |

> `PayloadSanitizer` is pattern-based and best-effort: a defense-in-depth layer, not a formal guarantee or an OS
> sandbox. Provider credentials should still be kept out of prompts and tool output.

## Zero-build frontend assets

All browser libraries are pinned, self-contained files in `public/vendor/` (see `public/vendor/VERSIONS.md`):

| Library | Version |
| :--- | :--- |
| htmx | `4.0.2` (with `hx-sse`) |
| diff2html | `3.4.52` |
| marked | `15.0.12` |
| highlight.js | `11.11.1` |

`public/app.js` is a native ES module importing feature modules from `public/js/`; `public/app.css` `@import`s themed
sheets from `public/css/`. The browser resolves both graphs directly over HTTP — no bundler, transpiler or Node step.
Static assets are served with `Cache-Control: public, max-age=0, must-revalidate`.

## Upstream API contracts

`rubik-web` does not monkey-patch `rubik`. Cooperative cancellation, the UI-agnostic interactive approval / `ask_user`
callback and a documented `on_step` event vocabulary are tracked through the upstream API gap workflow described in
`AGENTS.md` and `docs/DESIGN.md`.
