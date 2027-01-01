---
title: "Configuration & Remote Access"
order: 3
category: "Guides"
description: "Configure Rubik providers, expose rubik-web beyond loopback safely, and understand its authentication and HTTP security headers."
---

# Configuration & Remote Access

## Provider configuration

`rubik-web` does not maintain a separate provider store. It boots `Rubik::Config` per session and inherits your existing
Rubik setup — for example `~/.rubik/config.yml` or provider environment variables. At least one provider must be
configured before submitting a turn.

Model and role selection lives in the composer's model picker and is persisted per session through
`GET /sessions/:id/models` and `POST /sessions/:id/model`. Only allowlisted model fields (`role`, `provider`, `name`) are returned.

Subagent reactive wake-up can be turned off in Rubik configuration:

```yaml
subagents:
  reactive_wakeup: false
```

## Tool exposure policy & optional coeffects

- **Default-safe tool policy:** `Rubik::Web::ToolPolicy` disables runtime synthesis, service mutation, and REPL command
  tools (`synthesize_tool`, `synthesize_command`, `unsynthesize`, `provide_service`, `repair_runtime_service`,
  `exec_repl_command`) by default so multi-session Puma servers preserve per-session isolation. Local-only opt-in is
  available via `--allow-unsafe-tools` (or `Server.new(allow_unsafe_tools: true)`) for trusted single-user loopback
  sessions; browser requests and `Rubik::Config` cannot override this policy.
- **Dormant LSP & MCP by default:** unconfigured web sessions spawn zero LSP or MCP child processes. LSP activates only
  when `lsp.enabled: true` is explicitly set in a non-default config layer; MCP activates only when `mcp.servers` is
  configured and `mcp.enabled` is not `false`.
- **Per-session auto-apply:** defaults to `"manual"` in memory per session (`"manual" | "on_test" | "on_finish" | "always"`).
  At boot, web sessions override `buffer.auto_apply` (`"manual"`), `subagents.auto_apply_buffer` (`false`), and
  `buffer.model_can_apply` (`false`) in `Rubik::Config`'s in-memory session layer without modifying `~/.rubik/config.yml`
  or `.rubik/config.yml`. Explicit user `buffer.model_can_apply: false` is preserved even when opting into `"on_test"`,
  `"on_finish"`, or `"always"`. Per-session UI changes stay synchronized in memory for both the main loop and subagents
  (with `subagents.auto_apply_buffer` kept `false` so subagents follow the `buffer.auto_apply` ladder instead of forcing
  `"always"`).

## Loopback by default

The server binds to `127.0.0.1:4567` with no authentication middleware. This is the recommended mode for daily use.
Non-loopback binding is refused unless **both** conditions hold:

- `--allow-remote` is passed, and
- a token is supplied via `RUBIK_WEB_TOKEN` (preferred) or `--token TOKEN`.

Command-line arguments are readable via `/proc/<pid>/cmdline`, so `--token` is scrubbed from argv and the process title
after parsing; using `RUBIK_WEB_TOKEN` avoids exposing the secret in argv at startup altogether.

```bash
RUBIK_WEB_TOKEN='your-long-random-secret' \
  rubik-web --host 0.0.0.0 --port 4567 --allow-remote
```

> Generate a high-entropy token; never commit it, and do not reuse credentials from other services.

## Remote browser authentication

With remote binding enabled, `BrowserAuth` accepts either:

- `Authorization: Bearer <TOKEN>`, or
- an HMAC-signed, expiring `HttpOnly` cookie (`rubik_web_auth`, 12-hour TTL, `SameSite=Strict`, `Secure` when the
  trusted request scheme is HTTPS).

Browsers obtain the cookie from the CSRF-guarded `/auth` login form (`GET /auth`, `POST /auth` → `303` redirect to `/`).
This lets the `hx-sse` streaming connection (`fetch()` ReadableStream) and static assets authenticate without custom headers. The cookie carries an
HMAC-signed session value rather than the raw token, which stays server-side. Unauthenticated requests return
`401 Unauthorized`.

### Behind a TLS-terminating proxy

When a reverse proxy terminates TLS and forwards plain HTTP to `rubik-web`, `rack.url_scheme` is `http` and
`BrowserAuth` would issue cookies without `Secure` and reject `https://` login `Origin` headers. Opt in with
`--trust-forwarded-proto` (or `Server.new(trust_forwarded_proto: true)` /
`BrowserAuth.new(..., trust_forwarded_proto: true)`) so the **first hop** of `X-Forwarded-Proto: https` is
treated as the trusted request scheme for both `rubik_web_auth` and `roda.session`:

```bash
RUBIK_WEB_TOKEN='your-long-random-secret' \
  rubik-web --host 0.0.0.0 --port 4567 --allow-remote --trust-forwarded-proto
```

The proxy must also forward an allowed `Host` header (or set `--host <public-hostname>` so that hostname is added to
the allowlist); otherwise `HostAuthorization` rejects requests with `403 Forbidden`.

This is disabled by default. Enable it **only** when the proxy overwrites or strips `X-Forwarded-Proto` on incoming
requests; otherwise a direct client could spoof the header to influence cookie `Secure` flags and login `Origin`
checks. Direct `https` requests are always treated as secure regardless of this flag. The flag applies to token-authenticated
mode; loopback no-auth mode ignores forwarded headers.

## Host authorization (DNS rebinding protection)

`Rack::Protection::HostAuthorization` validates the `Host` header on **every** request, including `/auth`.

- Default loopback mode permits `localhost`, `127.0.0.1`, `[::1]` and `::1`.
- With `--allow-remote` and a wildcard bind (`0.0.0.0`, `::`, `[::]`), permitted hosts also include local non-loopback
  interface addresses from `Socket.ip_address_list` plus the configured `--host`.
- Invalid `Host` headers return `403 Forbidden`.

## CSRF, CSP and caching

- **CSRF:** all state-mutating requests (`POST`, `DELETE`) require a valid Roda `route_csrf` token, supplied via the
  `X-CSRF-Token` header or a form parameter. Missing or invalid tokens return `403 Forbidden`. Cookie-authenticated
  state-mutating requests still require a CSRF token.
- **CSP:** every response sends a strict `Content-Security-Policy` (`default-src 'self'`, no inline scripts) plus
  `X-Content-Type-Options`, `X-Frame-Options`, `Referrer-Policy` and `Cache-Control: no-store` on auth responses.
- **Static assets:** served with `Cache-Control: public, max-age=0, must-revalidate` so native ES-module sub-imports
  and `@import`ed stylesheets never pair fresh HTML with stale code.

## Shutdown & lifecycle

`INT`/`TERM` traps dispose all active sessions (`Runtime::Manager#dispose!`), cancel turn workers, close SSE streams and
unsubscribe `EventBus` listeners before Puma exits. Every session-scoped resource registers its inverse via
`ctx.on_dispose`, so shutdown drains with zero leaked threads or listeners.

Next: [HTTP & SSE API Reference](../api/) or [Architecture & Security Model](../architecture/).
