# frozen_string_literal: true

module Rubik
  module Web
    # Single source of truth for the Content-Security-Policy header value
    # (AGENTS.md §4: nonce-free strict CSP — no unsafe-inline/unsafe-eval,
    # no hx-csp.min.js). Shared by App's default_headers plugin and
    # BrowserAuth's SECURITY_HEADERS so every response — app page, login
    # page, and auth failures alike — sends the identical policy.
    module ContentSecurityPolicy
      VALUE = "default-src 'self'; script-src 'self'; style-src 'self'; " \
              "img-src 'self' data:; font-src 'self'; connect-src 'self'; " \
              "form-action 'self'; worker-src 'self'; " \
              "object-src 'none'; base-uri 'self'; frame-ancestors 'none'"
    end
  end
end
