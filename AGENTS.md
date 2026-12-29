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

- `rubik-web` consumes `rubik` strictly through its public Ruby API (`Rubik::Config`, `Rubik::Buffer::Manager`,
  `Rubik::Tools::Registry`, `Rubik::LLM::Router`, `Rubik::Orchestrator::Loop`, `Rubik::Runtime::Manager`,
  `Rubik::EventBus`).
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
