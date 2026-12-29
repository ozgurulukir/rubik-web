# Vendored Frontend Assets

All frontend libraries are vendored as pinned, self-contained static files so `rubik-web` works completely offline with zero Node.js/npm/bundler dependencies and zero runtime CDN requests.

| File | Library | Version | Source URL |
| :--- | :--- | :--- | :--- |
| `diff2html.min.js` | diff2html | `3.4.52` | `https://cdn.jsdelivr.net/npm/diff2html@3.4.52/bundles/js/diff2html.min.js` |
| `diff2html.min.css` | diff2html | `3.4.52` | `https://cdn.jsdelivr.net/npm/diff2html@3.4.52/bundles/css/diff2html.min.css` |
| `marked.min.js` | marked | `15.0.12` | `https://cdn.jsdelivr.net/npm/marked@15.0.12/marked.min.js` |
| `highlight.min.js` | highlight.js | `11.11.1` | `https://cdn.jsdelivr.net/gh/highlightjs/cdn-release@11.11.1/build/highlight.min.js` |
| `github-dark.min.css` | highlight.js (github-dark theme) | `11.11.1` | `https://cdn.jsdelivr.net/gh/highlightjs/cdn-release@11.11.1/build/styles/github-dark.min.css` |
| `htmx.min.js` | htmx (`htmx.org`, BSD-0-Clause) | `4.0.2` | `https://cdn.jsdelivr.net/npm/htmx.org@4.0.2/dist/htmx.min.js` |
| `hx-sse.min.js` | htmx SSE extension (`htmx.org`, BSD-0-Clause) | `4.0.2` | `https://cdn.jsdelivr.net/npm/htmx.org@4.0.2/dist/ext/hx-sse.min.js` |

## Integrity (SHA-256)

- `htmx.min.js`: `fd25ba3fe5e44768756f23862a6daa4f928192199a121e825e882e719bc8aabd`
- `hx-sse.min.js`: `650d88a96a017a50ca0e16ffcf8663ca9ebd12a7e2e73ab22086540e5924ce5f`

## Notes

- `htmx.min.js` and `hx-sse.min.js` auto-register via classic `<script>` tags (no `hx-ext` loader in htmx 4; SSE attributes use `hx-sse:connect`).
- `hx-csp.min.js` is intentionally omitted: it fails closed unless a per-request CSP `script[nonce]` and per-element `hx-nonce` attributes are present, whereas `rubik-web` enforces a nonce-free strict CSP (`default-src 'self'; script-src 'self'; style-src 'self'`).
- Core htmx request/swap/SSE flows never call `eval` or `Function`. Templates must avoid `hx-on:*`, `js:` expressions in `hx-vals`/`hx-confirm`, `javascript:` action URLs, and JS filters in `hx-trigger`.
- `<meta name="htmx-config" content="includeIndicatorCSS:false">` disables runtime `CSSStyleSheet` injection so all styling stays in `public/css/`.
