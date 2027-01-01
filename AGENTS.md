# AGENTS.md — rubik-web Engineering Guide & Invariants

Pure-Ruby, zero-build Web UI gem for embedding the `rubik` AI coding agent runtime over
**Roda 3 + Puma 8 + Rack 3 SSE + htmx 4 (`hx-sse`) + diff2html**.

See [README.md](README.md), [docs/api.md](docs/api.md), [docs/DESIGN.md](docs/DESIGN.md),
[docs/TOOL_POLICY.md](docs/TOOL_POLICY.md), [docs/REQUIREMENTS.md](docs/REQUIREMENTS.md), and
[.interface-design/system.md](.interface-design/system.md).

---

## Setup & Verification Commands

- **Install dependencies:** `bundle install`
- **Run test suite:** `bundle exec rake test`
- **Single test file:** `bundle exec ruby -Ilib -Itest test/test_<subject>.rb`
- **Lint:** `bundle exec rubocop`
- **Build gem:** `bundle exec rake build` (outputs `pkg/rubik-web-<version>.gem`)
- **Compile docs site:** `cd website && bundle exec nanoc compile`
- **Start local server:** `bundle exec bin/rubik-web --root /path/to/workspace`

---

## Core Architectural Invariants (Non-Negotiable)

Every change in this repository MUST preserve these invariants:

### 1. Zero-Build Frontend Invariant

- **No Node.js, npm, yarn, pnpm, bun, Vite, esbuild, or webpack.**
- All frontend assets live under `public/` (with third-party libraries vendored as pinned, self-contained files in
  `public/vendor/`).
- The gem must work completely offline after `gem install rubik-web` — no runtime CDN dependencies.

### 2. Pure-Ruby Embed Boundary Invariant

- `rubik-web` consumes `rubik` through its public Ruby API. The headline entry points are `Rubik::Config`,
  `Rubik::Buffer::Manager`, `Rubik::Tools::Registry`, `Rubik::LLM::Router`, `Rubik::Orchestrator::Loop`,
  `Rubik::Runtime::Manager`, and `Rubik::EventBus`. The **actual** upstream coupling surface in `lib/rubik/web/**`
  is wider than that headline list: the issue-#57 audit found **73 beyond-list upstream constants**. Under that same
  convention the current surface is **80** (the re-audit command below returns **92** unique `Rubik::…` tokens,
  minus the 7 headline entry points, the 3 internal `Rubik::Web::*` constants, and the 2 namespace aggregates
  `Rubik::Events` / `Rubik::Coeffects`; the two latest additions are `Rubik::Config::Scoped` and
  `Rubik::ProviderKey`). The categorized inventory below is the maintained record — when a change adds a new
  `Rubik::…` reference under `lib/rubik/web/`, update this inventory in the same PR (re-audit with
  `grep -rhoE 'Rubik::[A-Z][A-Za-z0-9_:]*' lib/rubik/web | sort -u`):
  - **Config / session isolation:** `Rubik::Config::Scoped` (superclass of the per-session `SessionConfig`
    wrapper around a caller-supplied `Rubik::Config`, `session_config.rb:13`; inherits parent values, keeps
    in-memory writes local, forwards `:project`/`:global` persistence to the parent).
  - **Buffer / platform:** `Rubik::Buffer::ApplyContract` (`model_can_apply?`, `goal_apply_contract`,
    `unapplied_goal_warning`; `session_auto_apply.rb:61,69`, `session_goals.rb:192`),
    `Rubik::Buffer::SnapshotStore` (+`SNAPSHOT_ID_PATTERN`, `buffer_service.rb:6`),
    `Rubik::Buffer::InvalidPathError` / `Rubik::Buffer::ApplyFailedError` (`buffer_service.rb:77,244`),
    `Rubik::Orchestrator::AutoApply` (`buffer_service.rb:156`, `session_auto_apply.rb:46`), `Rubik::ShellSync`
    (`buffer_service.rb:260`, `session.rb:62`), `Rubik::Platform` (`resolved_path_under?`, `popen_capture`, `which`,
    `home_dir`, `async_knob`; `buffer_service.rb:172`, `quality_action_service.rb:94,106`, `session_boot.rb:248`,
    `workspace_warmup.rb:30`), and the guarded `Rubik::Uris::VIRTUAL_PATH` (`buffer_service.rb:168`).
  - **REPL / headless commands:** the only direct `require "rubik/…"` in `lib/` (`headless_commands.rb:3`),
    `Rubik::Runtime::SynthesizedCommandContext` (superclass, `headless_commands.rb:25`),
    `Rubik::REPL::CommandRegistry` / `Rubik::REPL::CommandRunner` (`headless_commands.rb:45-46`),
    `Rubik::REPL::Commands::Workspace::ApprovalCommands.register_allow_cmd_command` (`headless_commands.rb:82` —
    registers the browser-reachable `!allow-cmd`; see `docs/TOOL_POLICY.md`),
    `Rubik::REPL::Commands::Base.parse_scope` (`headless_commands.rb:112`) and `Rubik::ProviderKey.normalize`
    (`headless_commands.rb:119`) — authoritative scope parser and flag normalizer used by
    `guard_allow_cmd_global_scope!` to reject `--global` in browser sessions — `Rubik::REPL::CommandParser`
    (`session_bang_commands.rb:17,43`), `Rubik::REPL::Pruner::Service.bind` (`session_coeffects.rb:74`), plus
    comment-only duck-typed readers `Rubik::REPL::Pruner::Harness` / `Rubik::Prompt::ContextCompactor`
    (`session.rb:72-73`).
  - **Orchestrator / runtime services:** `Rubik::Orchestrator::CancelledError` (+`.check!`),
    `Rubik::Orchestrator::TaskCancellation`, `Rubik::Orchestrator::GoalState`,
    `Rubik::Orchestrator::GoalLedger::Ledger`, `Rubik::Orchestrator::Subagent::Supervisor`
    (`session_boot.rb:217`), `Rubik::Runtime::TaskManager`, `Rubik::Runtime::IndexService`,
    `Rubik::Runtime::ASTService`, `Rubik::Runtime::ContextDisposedError`, `Rubik::Context::Index`,
    `Rubik::Context::RootHeuristics` (`workspace_warmup.rb:96`), `Rubik::AST::Graph`, `Rubik::AST::CacheStore`,
    `Rubik::Kernel::Dmesg`, and `Rubik::Prompt::ContextCompactor` (`session_context_window.rb:24,27`).
  - **Coeffects:** the `Rubik::Coeffects` module and its keys `DMESG`, `TASK_MANAGER`, `SKILL_MANAGER`,
    `LSP_MANAGER`, `MCP_MANAGER`, `SUBAGENT_SUPERVISOR`, `SHELL`, `UI_DIALOG`, `UI_APPROVAL`, `GUARD`
    (`session_coeffects.rb:15,20,35,82,89,136,150,153,156,161`), `GOAL_STATE`, `GOAL_LEDGER`, `STORAGE_STORE`
    (`session_goals.rb:121,128-132`), and `TASK_CANCELLATION` (`session_turn_execution.rb:152,166`), provided on the
    per-session runtime context — never via ambient globals.
  - **Storage / session persistence:** `Rubik::Storage::Layout.sessions_dir_for` (`session_boot.rb:160`),
    `Rubik::Session::Recorder` (`session_boot.rb:161`), `Rubik::Storage::Service` (`session_coeffects.rb:63-64`),
    `Rubik::Storage::Vakanuvis::Service.bind` (`session_coeffects.rb:71`), and `Rubik::Session::Manager`
    (`parse_session_file` / `list_sessions` / `session_search_dirs`, `history_service.rb:117,122,161`).
  - **Security / tools / LLM:** `Rubik::Security::Guard.for_config` (`session_boot.rb:179`),
    `Rubik::Tools::BaseTool` (superclass of the fail-closed `PolicyStub`, `tool_policy.rb:32`),
    `Rubik::Adapter::Registry` (`session_boot.rb:169`), `Rubik::LLM::Registry` (`session_coeffects.rb:134`),
    `Rubik::Skills::Manager`, `Rubik::LSP::Manager`, `Rubik::MCP::Manager` (`session_coeffects.rb:31,96,126`), and
    the browser-backed `Rubik::UI::Dialog` duck type (`web_dialog.rb:8`).
  - **Events / notices / text:** `Rubik::Events::` leaves (`SUBAGENT_STARTED`, `SUBAGENT_STATE_CHANGED`,
    `SUBAGENT_COMPLETED`, `SUBAGENT_ERROR_PAUSED`,
    `SUBAGENT_MESSAGE_TO_PARENT`, `UNIT_STATE_CHANGED`, `TURN_FINISHED`, `GOAL_FINISHED`, `GOAL_SUSPENDED`;
    `session_events.rb:12-17,32`), `SUBAGENT_AUTO_APPLIED` (`session_events.rb:28`, auto-apply handler only),
    `Rubik::SubagentContract::Notices` (`session_turns.rb:30`,
    `session_loop_notices.rb:69`, `subagent_notice_router.rb:36,50`), `Rubik::Text::ConversationRows`
    (`session_turns.rb:32`, `session_loop_notices.rb:71,73`), and `Rubik::Error` rescued by the partial routes.
  - **Guarded / duck-typed (optional upstream surfaces):** `Rubik::Log.warn`
    (`approval_broker.rb:268`, `audit_log.rb:11,66,69`, `buffer_service.rb:262-263`, `session_context_window.rb:81,84`,
    `session_coeffects.rb:179-180`, `session_turn_execution.rb:133-134`, `subagent_notice_router.rb:182,184`,
    `workspace_warmup.rb:53,55,89-90`; `session_disposal.rb` now routes its disposal-anomaly
    entries through `Rubik::Web::AuditLog` #65, so it no longer references `Rubik::Log` directly)
    and `Rubik::Redactor`
    (`payload_sanitizer.rb:38,54`, `transcript_reader.rb:32`) are only touched behind
    `defined?`/`respond_to?` guards, so their absence degrades gracefully rather than breaking boot.
- Never shell out to `bin/rubik` or scrape TTY/ANSI output.
- Never monkey-patch `rubik` internals; if an embedder contract is missing (e.g., cancellation, interactive approval
  callback, `on_step` event types), add a clean UI-agnostic contract in the `rubik` repo instead.
- **Upstream API Gap Issue Workflow:** Whenever a missing or incomplete public API contract is discovered in `rubik`:
  1. Open an enhancement issue in `ozgurulukir/rubik` proposing the clean, UI-agnostic public contract (describe it in
     general embedder / non-TTY terms — do **not** mention `rubik-web`).
  2. Open a matching follow-up tracking issue in `ozgurulukir/rubik-web` linking to the upstream issue, noting what to
     wire up once the upstream contract ships.

### 3. Server & Concurrency Invariant (Puma + Rubik Fiber Scheduler)

- **Thread-based server only (Puma 8).** Do NOT switch to Fiber-based servers (e.g., Falcon/`async`) that install a
  global `Fiber.set_scheduler` and collide with `Rubik::Concurrency::Boundary`.
- **No ambient globals:** Never read or mutate `Rubik.current_shell`, `Rubik.runtime_manager`, or `Rubik.runtime`.
  Always pass an explicit per-session `Shell` facade and `Rubik::Runtime::Context` (`ctx.extend`).
- **Workspace serialization:** A single `Rubik::Buffer::Manager` and `Rubik::Orchestrator::Loop` MUST NOT be mutated
  concurrently by overlapping HTTP requests. Guard each workspace session with an explicit mutex / single-active-turn
  lock.
- **Parked sessions keep running work:** Switching the default session parks the previous one without disposing it;
  its staged buffer, broadcaster, and in-flight work stay attached. A parked session with `turn_active?` or any
  `running_subagents` / `running_tasks` / `pending_approvals` > 0 is exempt from LRU eviction (`docs/DESIGN.md` §4.5).
- **SSE stream isolation:** Run `Loop#run` on a dedicated worker thread per turn and push `on_step` events through a
  bounded `Thread::Queue` to the Rack 3 SSE stream. Keep a single `#sse-bridge` `hx-sse:connect` stream per workspace
  tab, and handle client disconnect (`IOError` / `Errno::EPIPE` / `Errno::ECONNRESET`) cleanly by unsubscribing the
  client queue (`broadcaster.unsubscribe(queue)`) without cancelling the in-flight turn.

### 4. Security-by-Default Invariant

- **Loopback only by default:** Bind to `127.0.0.1` unless the user explicitly passes `--host`. Refuse non-loopback
  binding without an explicit opt-in flag and authentication token.
- **DNS rebinding protection:** `Rack::Protection::HostAuthorization` (or strict `Host` header allowlist for `localhost`
  / `127.0.0.1` / `[::1]` / `::1`) MUST be active on every request.
- **CSRF protection:** All state-mutating endpoints (`POST`, `PUT`, `PATCH`, `DELETE`) MUST validate CSRF tokens (Roda
  `route_csrf`).
- **No secrets in browser or logs:** Provider API keys and `SecretStore` values MUST never be serialized into HTML,
  JSON, SSE payloads, or logs.
- **Strict CSP & ERB partial escaping:** Escape every interpolated value in `views/partials/_*.erb` with `h(...)`.
  Keep nonce-free strict CSP (no `hx-on:*`, `js:` expressions, inline `style=`, inline `<script>`, or `hx-csp.min.js`).
- **Workspace path confinement:** All file/diff/apply operations MUST go through `Rubik::Buffer::Manager` path
  sanitization — never read/write arbitrary filesystem paths from request parameters.

### 5. Virtual Buffer Safety Invariant

- Model edits stage in `Rubik::Buffer::Manager` and MUST NOT be flushed to disk automatically without explicit user
  action (`apply!` endpoint) or explicit user-configured auto-apply.
- Attach `Rubik::Buffer::SnapshotStore` on session boot so `apply!` remains crash-durable.

### 6. Spatiotemporal Disposal Invariant

- Every session-scoped resource (EventBus subscriptions, background turn threads, runtime child contexts) MUST register
  its inverse via `ctx.on_dispose` so closing a session or shutting down Puma drains cleanly with zero leaked threads or
  listeners.

---

## Code Style & Testing Rules

- `# frozen_string_literal: true` at the top of every Ruby file.
- Keep files small and cohesive (target <= 200 lines; split approaching 300 lines).
- Follow the UI tokens, layout proportions, and component patterns in
  [.interface-design/system.md](.interface-design/system.md) when modifying `views/` or `public/`.
- Test HTTP routes with `rack-test` and fake/scripted `Rubik::LLM::BaseProvider` doubles — never hit live LLM APIs in
  tests.
- Use temporary directories cleaned up in `teardown` for workspace tests.
