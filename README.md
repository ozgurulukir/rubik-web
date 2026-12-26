# rubik-web

Zero-build, pure-Ruby Web UI for the [Rubik](https://github.com/ozgurulukir/rubik) AI coding agent runtime.

Built on **Roda 3 + Puma 8 + Rack 3 SSE + Datastar + diff2html** — no Node.js, no npm, no bundler step. Install as a Ruby gem and launch against any local workspace.

## Stack

- **Runtime:** `rubik` (`>= 0.22`) embedded programmatically (no CLI scraping, no PTY hacks)
- **Web Server:** Roda 3 + Puma 8 (multi-threaded; preserves Rubik's per-thread Fiber Scheduler boundaries)
- **Streaming:** Rack 3 SSE (`text/event-stream`) bridging `Orchestrator::Loop#on_step` and `Rubik::EventBus`
- **Frontend (zero-build):** Datastar (SSE-first DOM & signal reactivity), `diff2html` (virtual buffer diff viewer), `marked` + `highlight.js` (Markdown & syntax highlighting), modern CSS custom properties
- **Security:** Loopback-only binding (`127.0.0.1`) by default, `Rack::Protection::HostAuthorization` (DNS rebinding protection), CSRF protection via Roda `route_csrf`

## Installation

### Local development (alongside `../rubik`)

```bash
cd ~/Projects/rubik-web
bundle install
```

### As a Ruby gem (once published)

```bash
gem install rubik-web
```

## Usage

```bash
# Start Web UI for the current directory (binds 127.0.0.1:4567)
bundle exec bin/rubik-web

# Specify workspace and port
bundle exec bin/rubik-web --root ~/Projects/my-app --port 4567
```

## Documentation

- [Design Document](docs/DESIGN.md) — Architecture, SSE bridge, session/workspace concurrency, security model, and zero-build frontend plan
- [Project Requirements](docs/REQUIREMENTS.md) — Functional & non-functional requirements, MVP scope, phases, and acceptance criteria
- [AGENTS.md](AGENTS.md) — Engineering guidelines and architectural invariants

## License

MIT
