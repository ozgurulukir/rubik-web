# frozen_string_literal: true

require "digest"
require "openssl"
require "rack/utils"
require "securerandom"

module Rubik
  module Web
    # Accepts either a Bearer token or an HMAC-signed, expiring cookie derived
    # from that token. The raw token never appears in cookies, HTML, or logs.
    # A browser obtains the cookie via the POST /auth login form (CSRF-guarded),
    # so EventSource and static assets work without custom request headers.
    class BrowserAuth
      COOKIE_NAME = "rubik_web_auth"
      CSRF_COOKIE_NAME = "rubik_web_login_csrf"
      LOGIN_PATH = "/auth"
      COOKIE_TTL = 12 * 60 * 60
      BEARER_PATTERN = /\ABearer\s++(.+)\z/i
      HEX_PATTERN = /\A[0-9a-f.]+\z/
      SECURITY_HEADERS = {
        "content-security-policy" => "default-src 'self'; script-src 'self'; style-src 'self'; " \
                                     "img-src 'self' data:; font-src 'self'; connect-src 'self'; " \
                                     "object-src 'none'; base-uri 'self'; frame-ancestors 'none'",
        "x-content-type-options" => "nosniff",
        "x-frame-options" => "DENY",
        "referrer-policy" => "no-referrer",
        "cache-control" => "no-store"
      }.freeze

      def initialize(app, token:)
        @app = app
        @token = token.to_s
        if @token.strip.empty?
          raise ArgumentError,
                "Cannot enable BrowserAuth with an empty or whitespace-only token. " \
                "To fix, pass a non-empty token, or omit authentication entirely " \
                "(loopback no-auth mode) instead of supplying a blank token."
        end

        @signing_key = OpenSSL::HMAC.digest("SHA256", @token, "rubik-web-auth-cookie-v1")
        @fingerprint = Digest::SHA256.hexdigest(@token)[0, 16]
      end

      def call(env)
        return handle_login(env) if env["PATH_INFO"].to_s == LOGIN_PATH

        bearer = extract_bearer(env)
        return unauthorized(env) if bearer && !secure_token?(bearer)

        if bearer || valid_cookie?(env)
          status, headers, body = @app.call(env)
          set_auth_cookie(headers, env) if bearer && !valid_cookie?(env)
          return [status, headers, body]
        end

        unauthorized(env)
      end

      private

      def handle_login(env)
        return method_not_allowed unless ["GET", "POST"].include?(env["REQUEST_METHOD"])

        env["REQUEST_METHOD"] == "POST" ? submit_login(env) : login_page(env)
      end

      def submit_login(env)
        body = env["rack.input"]&.read(4096).to_s
        params = Rack::Utils.parse_nested_query(body)
        csrf = params["csrf"].to_s
        cookie_csrf = read_cookie(env, CSRF_COOKIE_NAME).to_s
        token = params["token"].to_s

        unless !csrf.empty? && Rack::Utils.secure_compare(csrf, cookie_csrf) &&
               !token.empty? && secure_token?(token) && origin_allowed?(env)
          return login_page(env, error: "Invalid token")
        end

        headers = SECURITY_HEADERS.merge("content-type" => "text/plain; charset=utf-8")
        set_auth_cookie(headers, env)
        clear_cookie(headers, CSRF_COOKIE_NAME, path: LOGIN_PATH, secure: secure_request?(env))
        [303, headers.merge("location" => "/"), []]
      end

      def login_page(env, error: nil)
        csrf = SecureRandom.urlsafe_base64(24)
        headers = SECURITY_HEADERS.merge("content-type" => "text/html; charset=utf-8")
        set_cookie(headers, CSRF_COOKIE_NAME, csrf, path: LOGIN_PATH,
                                                    max_age: 600, secure: secure_request?(env))
        message = error ? "<p role=\"alert\">#{Rack::Utils.escape_html(error)}</p>" : ""
        html = <<~HTML
          <!DOCTYPE html>
          <html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
          <title>Rubik — Sign in</title></head>
          <body><main><h1>Rubik</h1>#{message}
          <form method="post" action="#{LOGIN_PATH}">
          <input type="hidden" name="csrf" value="#{Rack::Utils.escape_html(csrf)}">
          <label for="token">Access token</label>
          <input id="token" name="token" type="password" autocomplete="current-password" required autofocus>
          <button type="submit">Sign in</button>
          </form></main></body></html>
        HTML
        [401, headers, [html]]
      end

      def unauthorized(env)
        return login_page(env) if env["PATH_INFO"] == "/" && env["HTTP_ACCEPT"].to_s.include?("text/html")

        [
          401,
          SECURITY_HEADERS.merge(
            "content-type" => "text/plain; charset=utf-8",
            "www-authenticate" => 'Bearer realm="rubik-web"'
          ),
          ["Unauthorized"]
        ]
      end

      def method_not_allowed
        [405, SECURITY_HEADERS.merge("content-type" => "text/plain; charset=utf-8", "allow" => "GET, POST"),
         ["Method Not Allowed"]]
      end

      def extract_bearer(env)
        match = BEARER_PATTERN.match(env["HTTP_AUTHORIZATION"].to_s)
        match ? match[1] : nil
      end

      def secure_token?(provided)
        !provided.empty? && Rack::Utils.secure_compare(provided, @token)
      end

      def valid_cookie?(env)
        raw = read_cookie(env, COOKIE_NAME)
        return false unless raw && HEX_PATTERN.match?(raw)

        fingerprint, exp, _nonce, signature = raw.split(".", 4)
        return false unless fingerprint && exp && signature
        return false unless Rack::Utils.secure_compare(fingerprint, @fingerprint)
        return false unless exp.to_i > Time.now.to_i

        expected = OpenSSL::HMAC.hexdigest("SHA256", @signing_key, raw.rpartition(".").first)
        Rack::Utils.secure_compare(signature, expected)
      end

      def set_auth_cookie(headers, env)
        exp = Time.now.to_i + COOKIE_TTL
        payload = "#{@fingerprint}.#{exp}.#{SecureRandom.hex(8)}"
        signature = OpenSSL::HMAC.hexdigest("SHA256", @signing_key, payload)
        set_cookie(headers, COOKIE_NAME, "#{payload}.#{signature}", path: "/",
                                                                    max_age: COOKIE_TTL, secure: secure_request?(env))
      end

      def set_cookie(headers, name, value, path:, max_age:, secure:)
        Rack::Utils.set_cookie_header!(headers, name, value: value, path: path, max_age: max_age,
                                                      httponly: true, same_site: :strict, secure: secure)
      end

      def clear_cookie(headers, name, path:, secure:)
        set_cookie(headers, name, "", path: path, max_age: 0, secure: secure)
      end

      def read_cookie(env, name)
        Rack::Utils.parse_cookies_header(env["HTTP_COOKIE"].to_s)[name]
      end

      def origin_allowed?(env)
        origin = env["HTTP_ORIGIN"].to_s
        return true if origin.empty?

        scheme = env["rack.url_scheme"]
        expected = "#{scheme}://#{env['HTTP_HOST']}"
        default_port = scheme == "https" ? ":443" : ":80"
        [origin, expected].map { |value| value.delete_suffix(default_port) }.uniq.size == 1
      end

      def secure_request?(env)
        env["rack.url_scheme"] == "https"
      end
    end
  end
end
