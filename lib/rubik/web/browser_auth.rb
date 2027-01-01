# frozen_string_literal: true

require "digest"
require "openssl"
require "rack/utils"
require "securerandom"
require_relative "audit_log"
require_relative "content_security_policy"
require_relative "request_scheme"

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
      # #58: failed credential attempts per client IP are counted in-memory;
      # reaching the limit blocks further login/bearer attempts with 429
      # until the window (anchored at the first failure) expires. A
      # successful login/bearer authentication resets that IP's counter.
      # Only wrong credentials (Bearer or login form token) accrue failures:
      # CSRF/Origin rejections are audited separately and never throttle an IP.
      # The counter is bounded by purging expired entries and capping distinct IPs.
      FAILED_LOGIN_LIMIT = 5
      FAILED_LOGIN_WINDOW_SECONDS = 60
      MAX_FAILED_ATTEMPT_IPS = 1024
      BEARER_PATTERN = /\ABearer\s++(.+)\z/i
      HEX_PATTERN = /\A[0-9a-f.]+\z/
      SECURITY_HEADERS = {
        "content-security-policy" => ContentSecurityPolicy::VALUE,
        "x-content-type-options" => "nosniff",
        "x-frame-options" => "DENY",
        "referrer-policy" => "no-referrer",
        "cache-control" => "no-store"
      }.freeze

      def initialize(app, token:, trust_forwarded_proto: false)
        @app = app
        @token = token.to_s
        if @token.strip.empty?
          raise ArgumentError,
                "Cannot enable BrowserAuth with an empty or whitespace-only token. " \
                "To fix, pass a non-empty token, or omit authentication entirely " \
                "(loopback no-auth mode) instead of supplying a blank token."
        end

        # Only honor X-Forwarded-Proto when explicitly opted in (a TLS-terminating
        # proxy that overwrites the header). Untrusted clients can otherwise spoof
        # it to influence cookie Secure flags and login Origin checks.
        @trust_forwarded_proto = trust_forwarded_proto == true
        @signing_key = OpenSSL::HMAC.digest("SHA256", @token, "rubik-web-auth-cookie-v1")
        @fingerprint = Digest::SHA256.hexdigest(@token)[0, 16]
        @failed_attempts = {}
        @failed_attempts_mutex = Mutex.new
      end

      def call(env)
        RequestScheme.trust!(env, @trust_forwarded_proto)
        return handle_login(env) if env["PATH_INFO"].to_s == LOGIN_PATH

        bearer = extract_bearer(env)
        return too_many_requests(env) if bearer && throttled?(env)

        if bearer && !secure_token?(bearer)
          record_failed_attempt(env)
          AuditLog.emit(event: :auth_failed, result: :deny, env: env, detail: :bearer)
          return unauthorized(env)
        end

        if bearer || valid_cookie?(env)
          if bearer
            AuditLog.emit(event: :auth_succeeded, result: :allow, env: env, detail: :bearer)
            reset_failed_attempts(env)
          end
          status, headers, body = @app.call(env)
          set_auth_cookie(headers, env) if bearer && !valid_cookie?(env)
          return [status, headers, body]
        end

        AuditLog.emit(event: :auth_failed, result: :deny, env: env, detail: :missing_credentials)
        unauthorized(env)
      end

      private

      def handle_login(env)
        return method_not_allowed unless ["GET", "POST"].include?(env["REQUEST_METHOD"])

        env["REQUEST_METHOD"] == "POST" ? submit_login(env) : login_page(env)
      end

      def submit_login(env)
        return too_many_requests(env) if throttled?(env)

        body = env["rack.input"]&.read(4096).to_s
        params = Rack::Utils.parse_nested_query(body)
        csrf = params["csrf"].to_s
        cookie_csrf = read_cookie(env, CSRF_COOKIE_NAME).to_s
        token = params["token"].to_s

        # CSRF and Origin are gate checks, not credential guesses: reject them
        # without accruing throttle failures so forged cross-origin/form posts
        # from a shared NAT IP cannot lock out legitimate logins or Bearer calls.
        return reject_login(env, :login_csrf) unless !csrf.empty? && Rack::Utils.secure_compare(csrf, cookie_csrf)
        return reject_login(env, :login_origin) unless origin_allowed?(env)
        return reject_login(env, :login_form, throttle: true) unless !token.empty? && secure_token?(token)

        AuditLog.emit(event: :auth_succeeded, result: :allow, env: env, detail: :login_form)
        reset_failed_attempts(env)
        headers = SECURITY_HEADERS.merge("content-type" => "text/plain; charset=utf-8")
        set_auth_cookie(headers, env)
        clear_cookie(headers, CSRF_COOKIE_NAME, path: LOGIN_PATH, secure: secure_request?(env))
        [303, headers.merge("location" => "/"), []]
      end

      def reject_login(env, detail, throttle: false)
        record_failed_attempt(env) if throttle
        AuditLog.emit(event: :auth_failed, result: :deny, env: env, detail: detail)
        login_page(env, error: "Invalid token")
      end

      def too_many_requests(env)
        AuditLog.emit(event: :auth_throttled, result: :deny, env: env, detail: :too_many_failed_attempts)
        retry_after = FAILED_LOGIN_WINDOW_SECONDS - (Time.now.to_i - failed_window_start(env).to_i)
        retry_after = 1 if retry_after < 1
        [
          429,
          SECURITY_HEADERS.merge(
            "content-type" => "text/plain; charset=utf-8",
            "retry-after" => retry_after.to_s
          ),
          ["Too Many Requests"]
        ]
      end

      # Failed-login throttling (#58): per-IP counter anchored at the first
      # failure of the window; in-memory only, guarded by a Mutex because a
      # single BrowserAuth instance serves concurrent Puma threads. Bounded
      # by opportunistic pruning of expired entries and a hard cap on IPs.
      def client_ip(env)
        env["REMOTE_ADDR"].to_s.strip
      end

      def failed_window_start(env)
        @failed_attempts_mutex.synchronize do
          entry = @failed_attempts[client_ip(env)]
          entry ? entry[:window_start] : nil
        end
      end

      def throttled?(env)
        @failed_attempts_mutex.synchronize do
          prune_expired_failed_attempts if @failed_attempts.size >= MAX_FAILED_ATTEMPT_IPS
          key = client_ip(env)
          entry = @failed_attempts[key]
          return false unless entry

          if window_expired?(entry)
            @failed_attempts.delete(key)
            false
          else
            entry[:count] >= FAILED_LOGIN_LIMIT
          end
        end
      end

      def record_failed_attempt(env)
        @failed_attempts_mutex.synchronize do
          prune_expired_failed_attempts
          key = client_ip(env)
          entry = @failed_attempts[key]
          if entry.nil?
            @failed_attempts.delete(@failed_attempts.each_key.first) if @failed_attempts.size >= MAX_FAILED_ATTEMPT_IPS
            @failed_attempts[key] = { count: 1, window_start: Time.now.to_i }
          else
            entry[:count] += 1
          end
        end
      end

      def prune_expired_failed_attempts
        now = Time.now.to_i
        @failed_attempts.delete_if { |_ip, entry| window_expired?(entry, now) }
      end

      def reset_failed_attempts(env)
        @failed_attempts_mutex.synchronize { @failed_attempts.delete(client_ip(env)) }
      end

      def window_expired?(entry, now = Time.now.to_i)
        now - entry[:window_start] >= FAILED_LOGIN_WINDOW_SECONDS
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

        scheme = RequestScheme.scheme_for(env)
        expected = "#{scheme}://#{env['HTTP_HOST']}"
        default_port = scheme == "https" ? ":443" : ":80"
        [origin, expected].map { |value| value.delete_suffix(default_port) }.uniq.size == 1
      end

      def secure_request?(env)
        RequestScheme.https?(env)
      end
    end
  end
end
