# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Changed

- **Bounded `rubik` dependency to `~> 0.28.0` and synced all compatibility docs.** The gemspec previously allowed any
  `rubik >= 0.28.0` while user-facing docs still advertised `>= 0.26.0`, which could load a runtime lacking the
  `Rubik::Events::SUBAGENT_AUTO_APPLIED` contract used by `SessionEvents`. Follows the `rubik 0.27.0` completion-time
  `applied_files` payload and `rubik 0.28.0` mid-run `AutoApply.report_applied` / `SUBAGENT_AUTO_APPLIED` event.

### Security

- **Scrub `--token` from argv and the process title after CLI parsing**, and document `RUBIK_WEB_TOKEN` as the preferred
  token source in quickstarts so secrets are not exposed in `/proc/<pid>/cmdline` at startup.
- **Package `SECURITY.md` in the built gem** so installed copies ship the vulnerability reporting policy.

### Fixed

- **CLI bind failures now exit cleanly with an actionable message.** `SystemCallError` (for example `EADDRINUSE` from
  Puma) is rescued with a `Cannot bind ... To fix, ...` warning instead of dumping a Ruby backtrace.
- **CLI help and version no longer load the full runtime stack.** `bin/rubik-web` requires only the version and request
  size limit before parsing options, so `--help` / `--version` stay fast and work even when runtime dependencies are
  unavailable.

## [0.6.1] - 2026-12-29

### Fixed

- **Virtual Buffer Safety enforced across subagents and the main loop (`#39`).** `Session#auto_apply_mode` previously
  lived separately from `Rubik::Config`, so `rubik 0.26.0`'s default `subagents.auto_apply_buffer: true` silently
  flushed subagent edits to disk even in `"manual"` mode, and user `~/.rubik/config.yml` settings could leak into
  `Orchestrator::Loop` and `Prompt::ContextBuilder`. `SessionBoot` and `Session#set_auto_apply_mode!` now synchronize
  `buffer.auto_apply`, `subagents.auto_apply_buffer` (always `false` so subagents follow the mode ladder), and
  `buffer.model_can_apply` into `Rubik::Config`'s in-memory session layer (`persist: nil`) without modifying disk
  configs or wrapping `@config` in `Config::Scoped`. Explicit user `buffer.model_can_apply: false` in non-session
  layers (`env > project > global`) is preserved across sessions, and updates run outside `@state_mutex` under
  `@config_sync_mutex` with fail-closed rollback on partial errors.
- **Dark-theme `diff2html` row and line-number contrast restored.** An opaque `--canvas` background on
  `.d2h-code-line-ctn` and lower selector specificity hid red/green row tints in dark mode. `public/css/diff.css` now
  makes line containers transparent and matches `diff2html.min.css` specificity for row highlights, inline highlights,
  and line numbers.

### Changed

- **Documentation and website synced with v0.6.0 htmx 4 architecture.** Updated `docs/DESIGN.md`, `docs/api.md`,
  `docs/index.md`, `docs/REQUIREMENTS.md`, `AGENTS.md`, and `website/content/` to reflect `htmx 4.0.2 + hx-sse`,
  `#sse-bridge`, `/sessions/:id/partials/*`, `!allow-cmd`, `rubik >= 0.26.0`, and in-memory auto-apply sync. Refreshed
  all three website screenshots live against a real provider session with `#39` active and alternated landing section
  surfaces.

### Removed

- **Outdated `docs/assets/rubik-web-ui.png` removed from the gem.** Screenshots now live exclusively under
  `website/content/assets/screenshots/` (outside the built gem, keeping the package PNG-free and smaller).

### Known Issues

- **Live `buffer_updated` SSE event on background subagent auto-apply is deferred (`#40`).** When a user explicitly
  opts into a non-manual auto-apply mode, `rubik 0.26.0` emits no success event or `applied_files` payload after a
  subagent flushes to disk. Tracking upstream `ozgurulukir/rubik#1308`.

## [0.6.0] - 2026-12-29

### Added

- **htmx 4.0.2 + `hx-sse` offline partial architecture.** Vendored pinned BSD-0-Clause `htmx.min.js` and
  `hx-sse.min.js` (strict-CSP compatible with `includeIndicatorCSS:false`), added isolated `ViewRenderer#render_partial`
  rendering, global same-origin CSRF headers, widget lifecycle hooks (`public/js/htmx_lifecycle.js`), and
  `/sessions/:id/partials/*` routes with `h()`-escaped ERB templates.
- **Server-rendered workspace panels and SSE bridge.** Migrated diagnostics (tasks/dmesg), buffer recovery,
  history/sessions, subagents, approvals/`ask_user`, quality actions, goal banner, buffer panel actions, tool cards,
  messages, transcripts, model menu, and composer mutations to ERB partials behind a single `#sse-bridge`
  `hx-sse:connect` container while preserving `diff2html` and existing JSON APIs.
- **Multi-workspace URL routing.** Added deterministic `SessionManager.workspace_id_for(root_dir)`, dynamic
  `#app[data-workspace-id][data-session-id]` identity, and `GET /sessions/:id` and
  `GET /workspaces/:workspace_id/sessions/:id` routes (`404` unknown/mismatch, `410` disposed, `Cache-Control: no-store`).

### Changed

- **Minimum `rubik` dependency raised to `>= 0.26.0`.** Picks up upstream `BaseTool.requires` ancestor inheritance
  (`ozgurulukir/rubik#1297`, fixing `#1293`) so the 4 LSP tools are omitted from default tool schemas when `LSP_MANAGER`
  is absent (`29` → `25` default schemas).
- **Accessibility and design-token alignment.** Converted the model picker to an `aria-activedescendant` combobox, added
  palette wrap/`Home`/`End` keyboard navigation, returned focus on mobile sidebar close and turn transitions,
  extended two-step confirmation windows to `8s` with `aria-live` announcements, separated toast durations by severity
  with hover/focus pause, added CSP-safe `theme-bootstrap.js` for `prefers-color-scheme` without FOUC, and aligned
  `--amber-solid` / contrast tokens and badge semantics.

### Fixed

- **Streaming render noise and hydrate/SSE races.** Moved live streaming text out of the `role="log"` region until
  finalization, throttled markdown re-parsing on outputs over 4,000 characters, cached the markdown renderer, guarded
  async hydrates with `streamChunkSeq`/`hydrateRequestId`, deduplicated approval cards, and guarded module binds
  against duplicate initialization.
- **htmx 4 edge cases and parity gaps.** Fixed post-OOB `Escape` conflict dismissal, non-conflict apply error status
  reporting, quality action `409`/`422` preserving `#quality-output`, `hx-disable="find button[type=submit]"` on forms,
  subagent/buffer polling via `hx-sync="this:queue last"`, composer `htmx:error`/`rubik:turn-rejected` handling,
  quality action failure toast deduplication (`2s` `action:exitCode` window), `#btn-discard-all` confirmation timer
  resets, and `truthy?("0")` handling in timeline presenters.
- **Dead code and test reliability.** Removed unused `terminal_emitted` assignment in goal execution, preserved
  `~/.cache` via `XDG_CACHE_HOME` in tests to avoid repeated tree-sitter grammar downloads, synchronized SSE frames in
  approval tests, and restored the 4-square SVG favicon with cache-busted `theme-bootstrap.js`.
- **Upstream LSP omission guard enabled.** Removed the pending `skip` in `test/test_tool_policy.rb` and provided
  `LSP_MANAGER` on `session.runtime_manager.context` to match `SessionCoeffects`.

### Removed

- Removed unused vendored Datastar runtime (`public/vendor/datastar.js`) and references.
- Removed superseded client modules `public/js/api.js`, `public/js/diagnostics.js`, `public/js/buffer_recovery.js`,
  and `public/js/subagent-detail.js` after migrating them to htmx 4 partials and `#sse-bridge`.

## [0.5.0] - 2026-12-29

### Added

- Default-safe `Rubik::Web::ToolPolicy` disabling runtime synthesis, service mutation, and REPL command tools by default
  with local-only opt-in via `--allow-unsafe-tools` / `allow_unsafe_tools: true`, documented in `docs/TOOL_POLICY.md`.
- Session-scoped coeffects (`DMESG`, `TASK_MANAGER`, `IndexService`/`ASTService`, `WorkspaceWarmup`, `SKILL_MANAGER`,
  opt-in dormant `LSP`/`MCP`, `STORAGE_STORE`, `Vakanuvis`, and `Pruner`) with read-only `GET /sessions/:id/tasks` and
  `GET /sessions/:id/dmesg` endpoints and Tasks/Diagnostics review drawer tabs.
- Bounded in-memory conversation window compaction at turn boundaries and single-point `TURN_FINISHED` emission without
  mutating durable JSONL transcripts.
- Web-native buffer recovery (`GET /sessions/:id/buffer/snapshots`, `POST /sessions/:id/buffer/undo`,
  `POST /sessions/:id/buffer/rollback`), per-session in-memory `auto_apply` opt-in (`GET`/`POST /sessions/:id/buffer/auto_apply`),
  and allowlisted `test`/`lint`/`format` quality actions (`POST /sessions/:id/quality_actions`) streaming sanitized SSE
  output while preserving Virtual Buffer Safety.
- Async `goal_mode` execution (`POST /sessions/:id/goals`, `POST /sessions/:id/goals/cancel`) on a dedicated worker
  thread with `GOAL_STATE`/`GOAL_LEDGER` lifecycle management, identity-guarded ledger revocation, and live SSE progress.
- GitHub Actions CI workflow (`.github/workflows/ci.yml`) running `bundle exec rake test` and `bundle exec rubocop`.
- Headless bang commands (`!help`, `!status`, `!model`, `!diff`, `!buffers`, `!apply`, `!clear`, `!history`,
  `!subagents`, `!context`, `!allow-cmd`) dispatched through rubik's UI-agnostic `CommandRunner` before the agent loop runs, with
  multi-line bang blocks, clear unsupported messages for TTY-only commands, and `!apply` publishing `buffer_updated`
  through `BufferService`.
- Built-in tool security approvals now resolve through the runtime's `UI_APPROVAL` coeffect when a config-backed Guard
  asks for unclassified command execution, rendering inline Permission cards over SSE instead of depending on a TTY.

### Changed

- Minimum `rubik` dependency raised to `>= 0.25.0` for the headless command registry/runner, `UI_APPROVAL` security
  approval routing, and the `Rubik::ShellSync` post-apply context/AST sync contract.
- Explicit buffer apply and auto-apply sync the context index, AST graph, and AST cache through `ShellFacade`; a
  corrupt AST cache is treated as a miss so session boot still succeeds.

### Fixed

- Approval prompts and SSE payloads (including `turn_started` prompts) redact secret-shaped tokens before they reach
  the browser or logs.
- `!clear` leaves conversation history genuinely empty for the next LLM turn while keeping its confirmation in the
  transcript; multi-line bang turns observe cooperative cancellation between commands, and partial `!apply` failures
  report applied, skipped, and failed files explicitly.

## [0.4.0] - 2026-12-28

### Added

- Remote browser authentication: `BrowserAuth` accepts a Bearer token or an HMAC-signed, expiring `HttpOnly` cookie
  obtained through the CSRF-guarded `/auth` login form, so EventSource and static assets work in browsers without custom
  headers. Wildcard `--allow-remote` binds derive permitted `Host` values from local network interfaces, and
  `RUBIK_WEB_TOKEN` is honored as a token source.
- Session transcripts now record `tool_call` and `tool_result` step events with sanitized details, so persisted web
  conversations match Rubik CLI transcripts and render tool cards on hydration and refresh. When a final reply arrives
  without a trailing streaming chunk, `turn_completed.data.output` is rendered as fallback text.
- A styled, keyboard-accessible model picker popover (ARIA combobox/listbox) replaces the native `<select>` to match
  the workspace design system.

### Changed

- Session boot, turn execution, and resource routes extracted into dedicated modules (`SessionBoot`,
  `SessionTurnExecution`, `SessionResourceRoutes`); turn workers are drained before runtime disposal, cancellation
  tokens are managed under the state mutex, and approval events are queued in order.
- `PayloadSanitizer` now covers camelCase, dashed, credential, and cookie keys so provider secrets cannot reach SSE
  payloads, subagent trackers, or logged failures. The CSP no longer permits external HTTPS image sources, and rejected
  `Host` headers no longer write to the Rack error log.
- `EventSource` reconnects with exponential backoff and resyncs busy state on reconnect; async refreshes are sequenced
  and active-session events are isolated while previewing a transcript.
- Focus indicators now meet WCAG guidance (including High Contrast compatibility), and user message actions sit outside
  the bubble so short messages stay compact.
- `SIGINT`/`SIGTERM` shutdown disposes sessions and closes SSE streams before stopping Puma so Ctrl+C exits cleanly.
- Gem packaging builds its file list from directory globs so newly added source files are included automatically; docs
  and API reference aligned with runtime behavior.

### Fixed

- The user prompt is recorded at turn start rather than completion, so reloading mid-turn (or after a cancel or
  failure) keeps the chat in the transcript.
- Subagent polling continues after a turn ends while the Subagents tab is open, keeping background helpers from showing
  a stale `running` state.
- Force apply on an apply conflict is scoped to the paths of the last non-forced apply instead of overwriting every
  dirty file on disk.
- Jumping to a diff file matches the exact path (and suffix) across all headers before falling back to substring
  matching.
- `sanitizeUrl` rejects backslash-prefixed URLs such as `/\evil.com` that browsers normalize into protocol-relative
  external links, and inline Markdown link labels are sanitized.
- Concurrency and cache edge cases: weak and wildcard `ETag` handling, broadcaster close sentinel ordering, atomic
  pending wake-notice draining, `SessionManager#activate` leak on `TurnInProgressError`, partial-init disposal, bounded
  `ApprovalBroker` resolved entries, buffer SSE publishing outside the lock, and consistent model role validation.

## [0.3.0] - 2026-12-27

### Added

- Web sessions now provide the UI-agnostic yes/no approval callback, so confirmations asked through
  the runtime context can resolve through the same inline Permission cards as other broker requests
  (approve, deny, or the caller's fail-closed default on timeout/cancel) instead of depending on a TTY.
- A Subagents panel in the review drawer: a header button with a live count opens the panel on the Subagents tab, where
  each delegated helper appears as a selectable tab showing its task, live status, result, and a chronological
  context-flow timeline (state changes, questions, messages, pauses, compaction, completion). The panel opens
  automatically when a subagent starts during a turn, and `GET /sessions/:id/subagents` now also returns sanitized live
  instance state alongside the event snapshot.
- Buffer snapshot responses now carry a strong `ETag`; clients can revalidate with `If-None-Match` and receive
  `304 Not Modified` with an empty body when staged changes have not changed, avoiding a full diff transfer and
  re-render.
- A `Content-Security-Policy` header (`default-src 'self'`, no inline scripts) is sent on every response, and static
  assets are served with `Cache-Control: public, max-age=0, must-revalidate` so split ES-module sub-imports and
  `@import`ed stylesheets never serve stale code against fresh HTML.

### Changed

- Minimum `rubik` dependency raised to `>= 0.24.0` for cooperative turn cancellation and the UI approval callback.
- Turn cancellation is now cooperative: stopping a turn cancels the turn's cancellation token,
  which the runtime loop observes between steps, streaming chunks, and tool dispatches, instead
  of asynchronously raising into the worker thread. A provider blocked without yielding chunks
  will finish its current call before the stop takes effect.
- Frontend code split from single-file `public/app.js`/`public/app.css` into native ES modules (`public/js/`, loaded via
  `<script type="module">`) and `@import`ed stylesheets (`public/css/`) — still zero-build (no bundler or Node at
  runtime); vendored UMD libraries stay classic scripts.
- Workspace redesigned into a calmer, mainstream chat shell: warm graphite/alabaster surfaces, softer larger radii, a
  `15px` base font, and a larger empty-state hero with suggestion cards.
- Composer send state is guarded (disabled while a reply is running or the prompt is empty), Plan mode explains itself
  inline, starting a new conversation asks before discarding staged changes, and the Changes drawer opens automatically
  when the first staged edit arrives.
- Streaming assistant text is throttled to one render per animation frame, and the diff view is no longer rebuilt when a
  buffer refresh brings no changes.
- Text contrast now meets WCAG AA guidance in both themes (including darker solid fills behind white button labels),
  touch targets grow to `36–44px` on coarse pointers, and a skip link jumps straight to the conversation.
- Empty, loading, and disconnected states are clearer: transcript loading shows a progress row, and a lost live
  connection is surfaced instead of failing silently.

### Fixed

- The `ask_question` tool now works in web sessions: each session provides a browser-backed human dialog, so questions
  block the turn worker and render as inline cards (single-choice buttons or free text, multi-select checkboxes for
  `is_multi_select`) resolved through the existing approvals endpoints, instead of failing with "no UI dialog is
  available in this runtime context". Cancelling the turn, denying the card, or letting it time out (300s) surfaces as a
  cancelled question rather than a tool error.
- Subagent notices now reach the maestro in web sessions: questions, completions, messages, and pauses are enqueued into
  the active turn (or injected into conversation history when idle), and wake-worthy notices arriving while no turn is
  running start an autonomous turn — honoring the `subagents.reactive_wakeup` kill-switch — instead of stranding a
  blocked subagent until its question timed out.
- Previewing a past conversation from the sidebar is now blocked while a reply is in flight (with a plain-language
  notice and disabled history links), so the live timeline can no longer be overwritten mid-stream.

## [0.2.0] - 2026-12-27

### Added

- `POST /sessions` endpoint to create a session programmatically, with the workspace name exposed in the view context.
- Session persistence via `Rubik::Session::Recorder`: conversations survive restarts and resume with full history
  hydration.
- `DELETE /sessions/:id` endpoint: deletes the persisted transcript file and disposes the in-memory session (CSRF
  required, `409` while its turn is active). The sidebar exposes it as a two-click delete on each conversation row.
- Buffer snapshot now includes server-computed `stats` (`files`, `additions`, `deletions`) so the Changes drawer can
  summarize a diff without re-parsing it.
- Active sessions expose `created_at`, and the session list falls back to it (plus the last user prompt from live
  history) so in-memory conversations group and label correctly in the sidebar.
- Command palette (`Ctrl/Cmd+K` or the "Quick actions" sidebar row) for new conversation, panel/theme/sidebar toggles,
  and history search.
- Conversation search filter and Today / Yesterday / Previous 7 days / Older grouping with relative timestamps in the
  sidebar.
- Humanized tool activity rows ("Reading `app.rb`", spinner → check), a thinking indicator while a turn runs,
  per-message Copy actions, and a time-aware greeting on the empty state.
- `Enter` sends the prompt (`Shift+Enter` for a new line); `/` focuses the composer; sidebar collapsed state persists
  across reloads.
- `--open` launcher flag and CLI option validation in `bin/rubik-web`.
- Security headers on responses and a session status endpoint.
- Virtual buffer diff panel collapsed by default, with a toggle to expand it.
- Interface design system documented in `.interface-design/system.md`, alongside `POST /sessions` API documentation.

### Changed

- Workspace UI redesigned around a unified composer and diff drawer with conversation hydration; chat-first layout with
  a mobile drawer and clearer resume UX.
- Refined dark/light theme, floating composer, and empty-state suggestions; layout polish with favicon and
  reduced-motion support.
- Workspace chrome de-emphasized: session ID and version removed from the sidebar, "Staged buffer" renamed to
  plain-language "Changes", and empty Changes/Subagents groups hidden until they have content.
- Session routes and turn lifecycle extracted into dedicated modules (`session_routes.rb`, `session_turns.rb`) with
  hardened concurrency.
- Minimum `rubik` dependency raised to `>= 0.23.0`.
- Repository hygiene: `LICENSE`, `SECURITY.md`, Dependabot, a RubyGems trusted-publishing release workflow, and a CodeQL
  workflow for Ruby and JavaScript/TypeScript.
- README reorganized with a docs index, API reference, and UI screenshot.

### Fixed

- Double syntax highlight in conversation history after resume.
- Markdown sanitization, SSE lifecycle, and diff navigation hardened in the frontend.
- Buffer, approval, history, and model domain services hardened.
- Subagent supervisor wiring and `ShellFacade#commands`.
- Puma startup race in the server launcher.

## [0.1.0] - 2026-12-26

### Added

#### Phase 1 — Core MVP

- Pure-Ruby Web UI gem embedding `rubik` (`>= 0.22`) over Roda 3, Puma 8, Rack 3 SSE, Datastar, `marked`,
  `highlight.js`, and `diff2html` with zero Node/npm/bundler build steps.
- CLI launcher (`bin/rubik-web`) with loopback-only default binding (`127.0.0.1:4567`), explicit `--allow-remote` +
  `--token` guard, DNS rebinding protection (`Rack::Protection::HostAuthorization`), and CSRF protection (`route_csrf`).
- Isolated per-session `Rubik::Web::Session` and `Rubik::Web::SessionManager` with workspace serialization,
  crash-durable `Rubik::Buffer::SnapshotStore`, and spatiotemporal disposal via `ctx.on_dispose`.
- Real-time SSE streaming (`GET /sessions/:id/events`) bridging `Orchestrator::Loop#on_step` and `Rubik::EventBus` over
  bounded `Thread::Queue` channels with keepalive heartbeats.
- Virtual buffer inspection and explicit apply/discard workflow (`GET /sessions/:id/buffer`,
  `POST /sessions/:id/buffer/apply`, `POST /sessions/:id/buffer/discard`) with conflict detection and force-overwrite
  confirmation.
- Three-pane offline workspace UI (sidebar, streaming session timeline, unified/side-by-side diff viewer) with vendored
  frontend assets in `public/vendor/`.

#### Phase 2 — Interactive Control, History & Model Switching

- Active turn cancellation (`POST /sessions/:id/cancel`) with UI Stop button and `turn_cancelled` SSE event.
- Interactive approval and `ask_user` prompt broker (`GET /sessions/:id/approvals`,
  `POST /sessions/:id/approvals/:approval_id`) with inline Approve/Deny/Answer cards.
- Session history listing, transcript viewing, and session resume (`GET /sessions`, `GET /sessions/:id/transcript`,
  `POST /sessions/:id/resume`).
- Runtime model and role inspection/switching (`GET /sessions/:id/models`, `POST /sessions/:id/model`).

#### Phase 3 — Subagents, UX Polish & Gem Release Readiness

- Live subagent activity feed (`GET /sessions/:id/subagents` and SSE events `subagent_completed`,
  `subagent_error_paused`, `subagent_message_to_parent`, `unit_state_changed`).
- Persistent Dark / Light theme toggle (`#btn-theme-toggle`) backed by CSS custom properties and `localStorage`.
- Keyboard shortcuts (`Ctrl+Enter` / `Cmd+Enter` to submit prompt, `Esc` to cancel an active turn or dismiss transient
  error/conflict banners).
- Accessibility improvements (`aria-label` on action controls, `aria-live="polite"` on status badges and timeline,
  `:focus-visible` outlines).
- Verified gem packaging (`rubik-web.gemspec`) with full offline asset inclusion and automated gemspec tests.
