# Security Policy

## Reporting a Vulnerability

Please report security vulnerabilities privately through GitHub's **Security Advisories** feature (`Security` → `Advisories` → `New draft security advisory`) rather than opening a public issue.

Include:
- A clear description of the vulnerability and affected component or route.
- Steps to reproduce or a minimal proof of concept.
- Potential impact (for example: CSRF bypass, DNS rebinding, path traversal, or secret disclosure).

## Security Scope & Boundaries

`rubik-web` is designed as a local-first web interface for the `rubik` AI coding agent runtime:

- **Loopback binding by default:** Binds to `127.0.0.1` and rejects non-loopback hosts unless both `--allow-remote` and `--token` are explicitly provided.
- **DNS rebinding protection:** `Rack::Protection::HostAuthorization` enforces strict `Host` header validation on every request.
- **CSRF protection:** All state-mutating endpoints validate CSRF tokens via Roda `route_csrf`.
- **Secret isolation:** Provider API keys and `SecretStore` values are excluded from HTML, JSON, SSE payloads, and logs.
- **Workspace confinement:** File, diff, and apply operations go through `Rubik::Buffer::Manager` path sanitization. Note that virtual buffer approval gates disk writes for staged edits; it is not an OS-level sandbox for shell commands executed by agent tools.
