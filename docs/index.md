# rubik-web Documentation

Welcome to the `rubik-web` documentation. Return to [README.md](../README.md) for installation and quickstart
instructions.

## Reference

- [HTTP & SSE API Reference](api.md) — Endpoints, authentication, CSRF/Host rules, SSE event types, and error codes.
- [Vendored Frontend Assets](../public/vendor/VERSIONS.md) — Exact pinned versions of offline browser libraries
  (`htmx 4`, `hx-sse`, `diff2html`, `marked`, `highlight.js`).

## Architecture & Planning

- [Design Document](DESIGN.md) — System architecture, Roda 3 + Puma 8 concurrency model, SSE bridge, and upstream
  `rubik` API tracking.
- [Web UI Tool-Exposure Policy](TOOL_POLICY.md) — Default-safe tool policy, CLI-vs-Web parity boundary, and local
  opt-in instructions.
- [Project Requirements](REQUIREMENTS.md) — Functional and non-functional requirements, delivery phases, and MVP
  acceptance criteria.

## Project Operations

- [AGENTS.md](../AGENTS.md) — Non-negotiable architectural invariants, verification commands, and upstream API gap
  workflow.
- [CHANGELOG.md](../CHANGELOG.md) — Release history.
