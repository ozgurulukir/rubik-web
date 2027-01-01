# rubik-web

[![Gem Version](https://img.shields.io/gem/v/rubik-web.svg)](https://rubygems.org/gems/rubik-web)
[![Gem Downloads](https://img.shields.io/gem/dt/rubik-web.svg)](https://rubygems.org/gems/rubik-web)
[![CodeQL](https://github.com/ozgurulukir/rubik-web/actions/workflows/codeql.yml/badge.svg)](https://github.com/ozgurulukir/rubik-web/actions/workflows/codeql.yml)
[![Ruby >= 3.4](https://img.shields.io/badge/Ruby-%3E%3D%203.4-CC342D.svg)](https://www.ruby-lang.org/)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

## About

`rubik-web` is a standalone, zero-build, pure-Ruby Web UI gem for the [Rubik](https://github.com/ozgurulukir/rubik) AI
coding agent runtime.

Built on **Roda 3 + Puma 8 + Rack 3 SSE + diff2html**, it embeds `rubik` (`~> 0.28.0`) directly in-process
via its public Ruby API — with no Node.js, no npm, no asset bundler, and no runtime CDN dependencies.

![rubik-web chat workspace UI (dark theme)](website/content/assets/screenshots/rubik-web-ui.png)

![rubik-web conversation with staged diff2html review drawer](website/content/assets/screenshots/rubik-web-diff.png)

![rubik-web conversation view (light theme)](website/content/assets/screenshots/rubik-web-light.png)

## Quickstart

### Prerequisites

- **Ruby `>= 3.4.0`**
- **Bundler** (for local development)
- **Provider configuration:** `rubik-web` reads your existing Rubik configuration and provider API keys via
  `Rubik::Config` (for example `~/.rubik/config.yml` or provider environment variables). Configure at least one provider
  before starting a turn.

### Install

Local development (alongside `../rubik`):

```bash
bundle install
```

Or install the gem directly:

```bash
gem install rubik-web
```

### Launch

```bash
# Start Web UI for the current directory (binds 127.0.0.1:4567)
bundle exec bin/rubik-web

# Target a specific workspace and port
bundle exec bin/rubik-web --root ~/Projects/my-app --port 4567

# Remote binding (prefer the env var so the token is not passed on the command line)
RUBIK_WEB_TOKEN='YOUR_SECRET_TOKEN' \
  bundle exec bin/rubik-web --host 0.0.0.0 --port 4567 --allow-remote
```

`--token TOKEN` is also accepted, but command-line arguments are visible in `/proc/<pid>/cmdline`; prefer `RUBIK_WEB_TOKEN`
for remote deployments.

Open `http://127.0.0.1:4567` in your browser.

### CLI Flags

| Flag | Description | Default |
| :--- | :--- | :--- |
| `--root DIR` | Workspace root directory | Current working directory |
| `--host HOST` | Bind address | `127.0.0.1` |
| `--port PORT` | Port number | `4567` |
| `--allow-remote` | Allow binding to non-loopback interfaces (requires `--token` or `RUBIK_WEB_TOKEN`) | `false` |
| `--token TOKEN` | Authentication token for `--allow-remote` (overrides `RUBIK_WEB_TOKEN`; prefer the env var to avoid argv exposure) | `RUBIK_WEB_TOKEN` |
| `--open` | Open the web UI in the default browser | `false` |
| `--allow-unsafe-tools` | Opt in to runtime synthesis / REPL tools (see `docs/TOOL_POLICY.md`) | `false` |
| `--trust-forwarded-proto` | Trust first hop of `X-Forwarded-Proto: https` from a TLS proxy (only when the proxy overwrites/strips client XFP; see Configuration & Remote Access) | `false` |
| `-v`, `--version` | Show gem version and exit | — |

## Features

- **Pure-Ruby Embed:** Consumes `rubik` programmatically via its public Ruby API (`Rubik::Config`,
  `Rubik::Buffer::Manager`, `Rubik::Tools::Registry`, `Rubik::LLM::Router`, `Rubik::Orchestrator::Loop`,
  `Rubik::EventBus`) — no CLI subprocesses or TTY scraping.
- **Hybrid htmx 4 + SSE Architecture:** Uses a single `hx-sse:connect` stream per workspace tab (`fetch()` ReadableStream,
  zero `EventSource` duplication) with server-rendered ERB partials for discrete UI events (`buffer_updated`,
  `approval_*`, `subagent_*`, `goal_*`, `quality_action_*`, tool cards, transcripts, history, and model switching) and
  a minimal ES-module bridge for `rAF`-throttled token streaming (`chunk` / `chunk_end`) and `diff2html` previews.
  Sessions and workspaces are addressable via `/sessions/:id` and `/workspaces/:workspace_id/sessions/:id` (using a
  deterministic, path-safe `workspace_id` hash).
- **Virtual Buffer Safety & Quality Actions:** Agent file edits stage in `Rubik::Buffer::Manager` with unified and
  side-by-side `diff2html` previews, snapshot listing, undo/rollback, and per-session in-memory `auto_apply` opt-in
  (default `manual`). Nothing writes to disk until you explicitly click **Apply All** (with baseline conflict detection
  and crash-durable `SnapshotStore` support). Allowlisted **Test**, **Lint**, and **Format** actions stream sanitized
  output over SSE while keeping unapplied edits in memory. Buffer snapshots support conditional GET (`ETag` /
  `If-None-Match` → `304`), so unchanged diffs are not re-transferred.
- **Async Goal Mode:** Toggle **Goal** in the composer to run `Orchestrator::Loop#run(..., goal_mode: true)` on a
  dedicated worker thread with live SSE progress, `GOAL_STATE`/`GOAL_LEDGER` lifecycle management, and cooperative
  cancellation.
- **Tasks & Diagnostics Panels:** Read-only **Tasks** and **Diagnostics** (`dmesg`) tabs in the review drawer inspect
  session background tasks and kernel diagnostics without exposing secrets.
- **Turn Control & Inline Approvals:** Cancel in-flight turns (`Stop` button or `Esc`), and resolve pending interactive
  approvals or `ask_user` prompts inline without blocking on TTY stdin.
- **Headless Bang Commands:** Send `!`-prefixed commands in the chat input (`!help`, `!status`, `!model`, `!diff`,
  `!buffers`, `!apply`, `!clear`, `!history`, `!subagents`, `!context`, `!allow-cmd`) via `rubik`'s UI-agnostic `CommandRunner`.
  Output renders as a normal assistant turn over SSE; multi-line bang blocks dispatch line by line, TTY-only commands
  report a clear unsupported message, and `!apply` publishes `buffer_updated` through `BufferService`.
- **Session History & Model Switching:** Browse persisted sessions, inspect transcripts, resume previous sessions, and
  switch configured models or roles from the sidebar.
- **Live Subagent Panel:** The review drawer gains a Subagents tab (header button with a live running count) where each
  delegated helper can be followed from the moment it starts — task, live status, result, and a chronological
  context-flow timeline fed by `Rubik::EventBus` events (`unit_state_changed`, `subagent_completed`,
  `subagent_error_paused`, `subagent_budget_exhausted`, `subagent_context_compacted`, `subagent_auto_apply_failed`,
  `subagent_question`, `subagent_message_to_parent`) with deterministic cleanup on session disposal. Notices also reach
  the maestro: mid-turn they are enqueued into the running loop, and while idle a wake-worthy notice (question,
  completion, message, pause) starts an autonomous turn — disable with `subagents.reactive_wakeup: false`.
- **Offline UX & Accessibility:** Zero-build vendored assets in [`public/vendor/`](public/vendor/VERSIONS.md),
  persistent Dark / Light theme toggle, keyboard shortcuts (`Ctrl+Enter` / `Cmd+Enter` to send, `Esc` to cancel or
  dismiss banners), `aria-live` status regions, `:focus-visible` outlines, a skip link to the conversation, WCAG
  AA-oriented text contrast in both themes, and `36–44px` touch targets on coarse pointers.

## Security Boundaries

- **Loopback-only by default:** Binds to `127.0.0.1` and refuses non-loopback hosts unless both `--allow-remote` and a
  token (`RUBIK_WEB_TOKEN` preferred, or `--token`) are provided. Tokens passed via `--token` are scrubbed from argv and
  the process title after parsing, but the environment variable avoids exposing them in `/proc/<pid>/cmdline` at startup.
- **Remote browser authentication:** With remote binding enabled, requests accept `Authorization: Bearer <TOKEN>` or an
  HMAC-signed, expiring `HttpOnly` cookie obtained from the CSRF-guarded `/auth` login form (`SameSite=Strict`, `Secure`
  on HTTPS). The raw token is never stored in cookies, HTML, or logs.
- **DNS rebinding protection:** `Rack::Protection::HostAuthorization` validates the `Host` header on every request
  (loopback hosts by default; local interface hosts when wildcard-bound with `--allow-remote`).
- **CSRF protection:** All state-mutating requests (`POST`, `DELETE`) validate CSRF tokens via Roda `route_csrf`.
- **Content Security Policy & caching:** Every response sends a strict `Content-Security-Policy` (`default-src 'self'`);
  static assets are served with `Cache-Control: public, max-age=0, must-revalidate` so native ES-module sub-imports and
  `@import`ed stylesheets (which cannot carry the entry files' `?v=` token) never pair fresh HTML with stale code.
- **No secrets in browser or logs:** Provider API keys and `SecretStore` values are never serialized into HTML, JSON,
  SSE payloads, or logs.
- **Workspace confinement & approval scope:** File, diff, and apply operations go through `Rubik::Buffer::Manager` path
  sanitization. Virtual buffer approval gates disk writes for staged file edits; it is not an OS sandbox for arbitrary
  shell commands.

## Documentation

- [Documentation Index](docs/index.md) — Entry point to all guides and references
- [HTTP & SSE API Reference](docs/api.md) — Endpoints, security headers, SSE events, and status codes
- [Tool Exposure Policy](docs/TOOL_POLICY.md) — Default-safe tool policy and CLI-vs-Web parity boundary
- [Design Document](docs/DESIGN.md) — Architecture, SSE bridge, concurrency model, and vendored assets
- [Project Requirements](docs/REQUIREMENTS.md) — Functional/non-functional requirements, phases, and acceptance criteria
- [Vendored Asset Versions](public/vendor/VERSIONS.md) — Pinned offline frontend libraries
- [Changelog](CHANGELOG.md) — Release history
- [AGENTS.md](AGENTS.md) — Engineering guidelines and architectural invariants

## Development & Verification

```bash
bundle exec rake test
bundle exec rubocop
bundle exec rake build
```

## License

MIT
