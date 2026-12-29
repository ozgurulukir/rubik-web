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

- `diff2html.min.js`: `b230185322681a8d1c1ba7c92b022e547acaa183d0f6c26d9db1f5e2b0f8d102`
- `diff2html.min.css`: `20c04ae15359a748afc1e7d29f9d5bb3076cae19341e83132dcd86a851c50578`
- `marked.min.js`: `3e7e7d7feb3e5d58cb6c804f68ab5c24cc7e5eb6270fd6e5cbb9124739217d0c`
- `highlight.min.js`: `c4a399dd6f488bc97a3546e3476747b3e714c99c57b9473154c6fb8d259b9381`
- `github-dark.min.css`: `9f208d022102b1d0c7aebfecd8e42ca7997d5de636649d2b31ea63093d809019`
- `htmx.min.js`: `fd25ba3fe5e44768756f23862a6daa4f928192199a121e825e882e719bc8aabd`
- `hx-sse.min.js`: `650d88a96a017a50ca0e16ffcf8663ca9ebd12a7e2e73ab22086540e5924ce5f`

Every vendored file above (all files in this directory except `VERSIONS.md` itself) must be listed here with its SHA-256. This is enforced by `test/test_vendor_integrity.rb`, which runs in CI via `bundle exec rake test`: it fails if a vendored file is missing from this list, if a listed hash does not match the file on disk, or if a listed file is absent from disk. Regenerate a hash after a deliberate vendored-file update with `sha256sum public/vendor/<file>` and update the entry above in the same change.

## Notes

- `htmx.min.js` and `hx-sse.min.js` auto-register via classic `<script>` tags (no `hx-ext` loader in htmx 4; SSE attributes use `hx-sse:connect`).
- `hx-csp.min.js` is intentionally omitted: it fails closed unless a per-request CSP `script[nonce]` and per-element `hx-nonce` attributes are present, whereas `rubik-web` enforces a nonce-free strict CSP (`default-src 'self'; script-src 'self'; style-src 'self'`).
- Core htmx request/swap/SSE flows never call `eval` or `Function`. Templates must avoid `hx-on:*`, `js:` expressions in `hx-vals`/`hx-confirm`, `javascript:` action URLs, and JS filters in `hx-trigger`.
- `<meta name="htmx-config" content="includeIndicatorCSS:false">` disables runtime `CSSStyleSheet` injection so all styling stays in `public/css/`.
