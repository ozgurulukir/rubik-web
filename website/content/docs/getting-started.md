---
title: "Installation & Quickstart"
order: 1
category: "Guides"
description: "Install rubik-web, configure a provider, launch the local server and run your first streaming agent turn."
---

# Installation & Quickstart

## Prerequisites

- **Ruby `>= 3.4.0`** (matching `rubik`)
- **Bundler** for local development from a checkout
- **A configured Rubik provider:** `rubik-web` reads your existing Rubik configuration and provider API keys through
  `Rubik::Config` (for example `~/.rubik/config.yml` or provider environment variables). Configure at least one provider
  before starting a turn.

Runtime gem dependencies are minimal: `puma ~> 8.2`, `rack-protection ~> 4.1`, `roda ~> 3.111`, and `rubik ~> 0.28.0`.
There is no Node.js, npm, yarn, pnpm, esbuild or webpack anywhere in the stack.

## Install

Install the published gem:

```bash
gem install rubik-web
```

Or develop alongside a local `../rubik` checkout:

```bash
bundle install
```

Build the gem package locally with `bundle exec rake build` (writes `pkg/rubik-web-<version>.gem`).

## Launch

```bash
# Start the Web UI for the current directory (binds 127.0.0.1:4567)
bundle exec bin/rubik-web

# Target a specific workspace and port
bundle exec bin/rubik-web --root ~/Projects/my-app --port 4567

# Remote binding requires both --allow-remote and a token (env var avoids argv exposure)
RUBIK_WEB_TOKEN='YOUR_SECRET_TOKEN' \
  bundle exec bin/rubik-web --host 0.0.0.0 --port 4567 --allow-remote
```

`--token TOKEN` is also accepted, but its value is visible in `/proc/<pid>/cmdline`; prefer `RUBIK_WEB_TOKEN`.

Open `http://127.0.0.1:4567` in your browser. Use `--open` to launch the default browser automatically once Puma starts.

## CLI flags

| Flag | Description | Default |
| :--- | :--- | :--- |
| `--root DIR` | Workspace root directory | Current working directory |
| `--host HOST` | Bind address | `127.0.0.1` |
| `--port PORT` | Port number | `4567` |
| `--allow-remote` | Allow non-loopback binding (requires `--token` or `RUBIK_WEB_TOKEN`) | `false` |
| `--token TOKEN` | Authentication token for `--allow-remote` (overrides `RUBIK_WEB_TOKEN`; prefer the env var to avoid argv exposure) | `RUBIK_WEB_TOKEN` |
| `--open` | Open the Web UI in the default browser | `false` |
| `--allow-unsafe-tools` | Opt in to runtime synthesis / REPL tools (local-only; see Tool Exposure Policy) | `false` |
| `--trust-forwarded-proto` | Trust first hop of `X-Forwarded-Proto: https` from a TLS proxy (only when the proxy overwrites/strips client XFP; see Configuration & Remote Access) | `false` |
| `-v`, `--version` | Print gem version and exit | — |

## Your first turn

1. Start `rubik-web` pointed at a workspace directory with at least one provider configured.
2. Check that the server is healthy:

   ```bash
   curl http://127.0.0.1:4567/health
   # {"status":"ok","version":"0.6.1"}
   ```

3. Type a prompt in the composer and press `Ctrl+Enter` / `Cmd+Enter`.
4. Watch assistant text, tool calls and results stream into the timeline over `GET /sessions/:id/events`.
5. Agent file edits appear in the **Staged Changes** drawer as diffs. Nothing is written to disk until you click
   **Apply All** or **Apply** on a file. See [Usage & Workflows](../usage/) for the full review flow.

## Development & verification

```bash
bundle exec rake test       # rack-test suite with a scripted provider double (no live LLM calls)
bundle exec rubocop         # Ruby lint
bundle exec rake build      # package the gem
```

Tests use temporary directories cleaned up in `teardown` and never hit live LLM APIs.

Next: [Usage & Workflows](../usage/) or [Configuration & Remote Access](../configuration/).
