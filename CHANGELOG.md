# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.1.0] - 2026-12-26

### Added

#### Phase 1 — Core MVP
- Pure-Ruby Web UI gem embedding `rubik` (`>= 0.22`) over Roda 3, Puma 8, Rack 3 SSE, Datastar, `marked`, `highlight.js`, and `diff2html` with zero Node/npm/bundler build steps.
- CLI launcher (`bin/rubik-web`) with loopback-only default binding (`127.0.0.1:4567`), explicit `--allow-remote` + `--token` guard, DNS rebinding protection (`Rack::Protection::HostAuthorization`), and CSRF protection (`route_csrf`).
- Isolated per-session `Rubik::Web::Session` and `Rubik::Web::SessionManager` with workspace serialization, crash-durable `Rubik::Buffer::SnapshotStore`, and spatiotemporal disposal via `ctx.on_dispose`.
- Real-time SSE streaming (`GET /sessions/:id/events`) bridging `Orchestrator::Loop#on_step` and `Rubik::EventBus` over bounded `Thread::Queue` channels with keepalive heartbeats.
- Virtual buffer inspection and explicit apply/discard workflow (`GET /sessions/:id/buffer`, `POST /sessions/:id/buffer/apply`, `POST /sessions/:id/buffer/discard`) with conflict detection and force-overwrite confirmation.
- Three-pane offline workspace UI (sidebar, streaming session timeline, unified/side-by-side diff viewer) with vendored frontend assets in `public/vendor/`.

#### Phase 2 — Interactive Control, History & Model Switching
- Active turn cancellation (`POST /sessions/:id/cancel`) with UI Stop button and `turn_cancelled` SSE event.
- Interactive approval and `ask_user` prompt broker (`GET /sessions/:id/approvals`, `POST /sessions/:id/approvals/:approval_id`) with inline Approve/Deny/Answer cards.
- Session history listing, transcript viewing, and session resume (`GET /sessions`, `GET /sessions/:id/transcript`, `POST /sessions/:id/resume`).
- Runtime model and role inspection/switching (`GET /sessions/:id/models`, `POST /sessions/:id/model`).

#### Phase 3 — Subagents, UX Polish & Gem Release Readiness
- Live subagent activity feed (`GET /sessions/:id/subagents` and SSE events `subagent_completed`, `subagent_error_paused`, `subagent_message_to_parent`, `unit_state_changed`).
- Persistent Dark / Light theme toggle (`#btn-theme-toggle`) backed by CSS custom properties and `localStorage`.
- Keyboard shortcuts (`Ctrl+Enter` / `Cmd+Enter` to submit prompt, `Esc` to cancel an active turn or dismiss transient error/conflict banners).
- Accessibility improvements (`aria-label` on action controls, `aria-live="polite"` on status badges and timeline, `:focus-visible` outlines).
- Verified gem packaging (`rubik-web.gemspec`) with full offline asset inclusion and automated gemspec tests.
