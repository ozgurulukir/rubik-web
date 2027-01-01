# Security Policy

## Reporting a Vulnerability

Please report security vulnerabilities privately through GitHub's **Security Advisories** feature (`Security` →
`Advisories` → `New draft security advisory`) rather than opening a public issue.

Include:

- A clear description of the vulnerability and affected component or route.
- Steps to reproduce or a minimal proof of concept.
- Potential impact (for example: CSRF bypass, DNS rebinding, path traversal, or secret disclosure).

## Security Scope & Boundaries

`rubik-web` is designed as a local-first web interface for the `rubik` AI coding agent runtime:

- **Loopback binding by default:** Binds to `127.0.0.1` and rejects non-loopback hosts unless both `--allow-remote` and
  a token (`RUBIK_WEB_TOKEN` preferred, or `--token`) are explicitly provided. Prefer `RUBIK_WEB_TOKEN` over `--token`
  because command-line arguments appear in `/proc/<pid>/cmdline` at startup; `--token` is scrubbed from argv and the
  process title immediately after parsing.
- **Remote browser authentication:** When a token is configured, `Rubik::Web::Server::BrowserAuth` accepts either
  `Authorization: Bearer <TOKEN>` or an HMAC-signed, expiring `HttpOnly` cookie (`rubik_web_auth`, 12-hour TTL,
  `SameSite=Strict`, `Secure` when the trusted request scheme is HTTPS: direct `rack.url_scheme == "https"`, or with
  `--trust-forwarded-proto` the first hop of `X-Forwarded-Proto: https`). Roda's session cookie honors the same
  trusted scheme, so forwarded headers are ignored unless the proxy-trust flag is explicitly enabled. Browsers obtain
  the cookie through the CSRF- and origin-checked `/auth` login form; unauthenticated requests receive
  `401 Unauthorized` (or the login form for HTML `GET /`). The raw token is never placed in cookies, HTML, or logs.
- **DNS rebinding protection:** `Rack::Protection::HostAuthorization` enforces strict `Host` header validation on every
  request, including the `/auth` login page. Default mode allows `localhost`, `127.0.0.1`, `[::1]`, and `::1`; wildcard
  remote binds also allow local non-loopback interface addresses derived from `Socket.ip_address_list` plus the
  configured host.
- **CSRF protection:** All state-mutating requests (`POST`, `DELETE`) validate CSRF tokens via Roda `route_csrf`; the
  `/auth` login form has its own CSRF cookie and origin check.
- **Secret isolation:** Provider API keys and `SecretStore` values are excluded from HTML, JSON, SSE payloads, and logs.
- **Workspace confinement:** File, diff, and apply operations go through `Rubik::Buffer::Manager` path sanitization.
  Note that virtual buffer approval gates disk writes for staged edits; it is not an OS-level sandbox for shell commands
  executed by agent tools.
