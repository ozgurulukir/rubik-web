---
title: "Documentation"
order: 1
category: "Overview"
description: "Entry point to rubik-web guides, configuration notes, HTTP & SSE API reference and architecture documentation."
---

# rubik-web Documentation

`rubik-web` is a standalone, zero-build, pure-Ruby Web UI for the [Rubik](https://github.com/ozgurulukir/rubik) AI
coding agent runtime (v0.5.0, Ruby `>= 3.4.0`, `rubik >= 0.25.0`, MIT).

It runs **in-process** through Rubik's public Ruby API — no `bin/rubik` subprocess, no TTY/ANSI scraping, and no
monkey-patching of `rubik` internals. The browser talks to a Roda 3 + Puma 8 server over Rack 3 SSE, with all frontend
libraries vendored as pinned static files.

## Where to go next

- **[Installation & Quickstart](getting-started/)** — prerequisites, gem install, local development and CLI flags.
- **[Usage & Workflows](usage/)** — the three-pane workspace, streaming turns, virtual buffer approvals, cancellation,
  sessions, models and subagents.
- **[Configuration & Remote Access](configuration/)** — Rubik provider config, remote binding, token authentication
  and security headers.
- **[HTTP & SSE API Reference](api/)** — endpoints, status codes, CSRF/Host rules and the SSE event vocabulary.
- **[Architecture & Security Model](architecture/)** — stack, concurrency, lifecycle and vendored asset inventory.

## Project sources

The canonical repository files remain the source of truth for development:

| Resource | Repository path |
| :--- | :--- |
| README & quickstart | `README.md` |
| API reference | `docs/api.md` |
| Design document | `docs/DESIGN.md` |
| Requirements & acceptance criteria | `docs/REQUIREMENTS.md` |
| Vendored asset versions | `public/vendor/VERSIONS.md` |
| Changelog | `CHANGELOG.md` |
| Engineering invariants | `AGENTS.md` |

## Verify a local checkout

```bash
bundle install
bundle exec rake test
bundle exec rubocop
bundle exec rake build
```

Then launch the UI with `bundle exec bin/rubik-web --root /path/to/workspace` and open `http://127.0.0.1:4567`.
