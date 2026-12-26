# rubik-web

Zero-build, pure-Ruby Web UI for the [Rubik](https://github.com/ozgurulukir/rubik) AI coding agent runtime.

Built on **Roda 3 + Puma 8 + Rack 3 SSE + Datastar + diff2html** — no Node.js, no npm, no bundler step, and no runtime CDN dependencies. Install as a Ruby gem and launch against any local workspace.

## Features

- **Pure-Ruby Embed:** Consumes `rubik` (`>= 0.22`) programmatically via its public Ruby API (no CLI scraping or PTY hacks).
- **Real-Time SSE Streaming:** Streams assistant chunks, tool calls/results, LLM retries, approval requests, buffer updates, and subagent events over Rack 3 SSE (`text/event-stream`).
- **Virtual Buffer Safety:** Model edits stage in `Rubik::Buffer::Manager` with unified and side-by-side `diff2html` previews; nothing touches disk until you click **Apply All** (with conflict detection and crash-durable snapshots).
- **Interactive Controls:** Cancel active turns mid-flight, approve/deny tool or `ask_user` prompts inline, switch configured models/roles on the fly, and browse or resume past session transcripts.
- **Subagent Activity Feed:** Tracks live subagent lifecycle events (`subagent_completed`, `subagent_error_paused`, `subagent_message_to_parent`, `unit_state_changed`).
- **UX & Accessibility:** Persistent Dark / Light theme toggle, keyboard shortcuts (`Ctrl+Enter` / `Cmd+Enter` to send, `Esc` to stop an active turn or dismiss error/conflict banners), `aria-live` status regions, and `:focus-visible` outlines.

## Installation

### Local development (alongside `../rubik`)

```bash
cd ~/Projects/rubik-web
bundle install
```

### As a Ruby gem

```bash
gem install rubik-web
```

## CLI Usage

```bash
# Start Web UI for the current directory (binds 127.0.0.1:4567)
bundle exec bin/rubik-web

# Specify workspace and port
bundle exec bin/rubik-web --root ~/Projects/my-app --port 4567

# Remote binding (explicitly requires --allow-remote and --token)
bundle exec bin/rubik-web --host 0.0.0.0 --port 4567 --allow-remote --token YOUR_SECRET_TOKEN
```

### CLI Flags

| Flag | Description | Default |
| --- | --- | --- |
| `--root DIR` | Workspace root directory | Current working directory |
| `--host HOST` | Bind address | `127.0.0.1` |
| `--port PORT` | Port number | `4567` |
| `--allow-remote` | Allow binding to non-loopback interfaces (requires `--token`) | `false` |
| `--token TOKEN` | Authentication token required when `--allow-remote` is set | `nil` |
| `--open` | Open the Web UI in the default browser | `false` |
| `-v`, `--version` | Show gem version and exit | — |

## Keyboard Shortcuts & Theme

- **`Ctrl+Enter` / `Cmd+Enter`** (in prompt composer): Submit the current prompt.
- **`Esc`**: Cancel an active turn if one is running; otherwise dismiss the conflict banner and transient error notices.
- **Theme toggle** (`Light` / `Dark` button in the sidebar header): Switches between dark (default) and light themes and persists the preference in `localStorage`.

## HTTP Endpoints

| Method | Path | Description |
| --- | --- | --- |
| `GET` | `/` | Render three-pane workspace UI |
| `GET` | `/health` | Health check and version |
| `GET` | `/sessions` | List active and historical sessions |
| `GET` | `/sessions/:id/events` | SSE stream for session events |
| `POST` | `/sessions/:id/turns` | Start an agent turn (`prompt`, optional `model`, `plan_only`) |
| `POST` | `/sessions/:id/cancel` | Cancel the active turn |
| `GET` | `/sessions/:id/buffer` | Inspect staged dirty files and unified diff |
| `POST` | `/sessions/:id/buffer/apply` | Apply staged buffer changes to disk (`paths`, `force`) |
| `POST` | `/sessions/:id/buffer/discard` | Discard staged buffer changes |
| `GET` | `/sessions/:id/approvals` | List pending approval / `ask_user` requests |
| `POST` | `/sessions/:id/approvals/:approval_id` | Resolve an approval (`decision`, optional `answer`) |
| `GET` | `/sessions/:id/models` | List configured models and active model/role |
| `POST` | `/sessions/:id/model` | Switch active model/role |
| `GET` | `/sessions/:id/transcript` | Read persisted transcript for a session |
| `POST` | `/sessions/:id/resume` | Resume a past session into an active session |
| `GET` | `/sessions/:id/subagents` | Snapshot of recent subagent activity |

## Security Guarantees

- **Loopback-only by default:** Binds to `127.0.0.1` and refuses non-loopback hosts unless both `--allow-remote` and `--token` are provided.
- **DNS rebinding protection:** `Rack::Protection::HostAuthorization` enforces strict `Host` header validation on every request.
- **CSRF protection:** All state-mutating requests validate CSRF tokens via Roda `route_csrf`.
- **No secrets in browser or logs:** API keys and `SecretStore` values are never serialized into HTML, JSON, SSE payloads, or logs.
- **Workspace confinement:** All file, diff, and apply operations go through `Rubik::Buffer::Manager` path sanitization.

## Development & Verification

```bash
bundle exec rake test
bundle exec rubocop
bundle exec rake build
```

## Documentation

- [Design Document](docs/DESIGN.md) — Architecture, SSE bridge, session/workspace concurrency, security model, and zero-build frontend plan
- [Project Requirements](docs/REQUIREMENTS.md) — Functional & non-functional requirements, MVP scope, phases, and acceptance criteria
- [Changelog](CHANGELOG.md) — Release history
- [AGENTS.md](AGENTS.md) — Engineering guidelines and architectural invariants

## License

MIT
