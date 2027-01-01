# frozen_string_literal: true

require "fileutils"
require "json"
require "rack/mock"
require "socket"
require "tmpdir"
require_relative "test_helper"

class TestRemoteAuth < Minitest::Test
  TOKEN = "super-secret-remote-token"

  def setup
    @tmpdir = Dir.mktmpdir("rubik-web-remote-auth")
    @session_manager = Rubik::Web::SessionManager.new(default_root_dir: @tmpdir)
  end

  def teardown
    @session_manager&.dispose_all!
    FileUtils.rm_rf(@tmpdir) if @tmpdir
  end

  def build_server(**overrides)
    Rubik::Web::Server.new(
      host: "0.0.0.0",
      port: 4567,
      root: @tmpdir,
      allow_remote: true,
      auth_token: TOKEN,
      session_manager: @session_manager,
      **overrides
    )
  end

  def rack_session(app)
    Rack::Test::Session.new(Rack::MockSession.new(app))
  end

  def cookie_header(response)
    headers = response.respond_to?(:headers) ? response.headers : response
    Array(headers["set-cookie"])
  end

  def auth_cookie(response)
    entry = cookie_header(response).find { |line| line.start_with?("#{Rubik::Web::Server::BrowserAuth::COOKIE_NAME}=") }
    return nil unless entry

    entry.split(";").first
  end

  def cookie_for(response, name)
    cookie_header(response).find { |line| line.start_with?("#{name}=") }
  end

  def test_loopback_mode_is_unchanged_without_token
    server = Rubik::Web::Server.new(host: "127.0.0.1", root: @tmpdir, session_manager: @session_manager)
    session = rack_session(server.rack_app)

    session.get "/", {}, { "HTTP_HOST" => "127.0.0.1:4567" }
    assert_equal 200, session.last_response.status
    assert_nil auth_cookie(session.last_response)

    session.get "/app.js", {}, { "HTTP_HOST" => "127.0.0.1:4567" }
    assert_equal 200, session.last_response.status

    session.get "/health", {}, { "HTTP_HOST" => "127.0.0.1:4567" }
    assert_equal 200, session.last_response.status
  end

  def test_bearer_login_sets_signed_cookie_and_allows_html_static_and_sse
    server = build_server
    session = rack_session(server.rack_app)
    host = { "HTTP_HOST" => "127.0.0.1:4567" }

    session.get "/", {}, host.merge("HTTP_AUTHORIZATION" => "Bearer #{TOKEN}")
    assert_equal 200, session.last_response.status

    cookie = auth_cookie(session.last_response)
    refute_nil cookie, "expected signed auth cookie on Bearer login"
    refute_includes cookie, TOKEN, "raw token must never be stored in a cookie"
    set_cookie = cookie_header(session.last_response).find { |line| line.start_with?("#{Rubik::Web::Server::BrowserAuth::COOKIE_NAME}=") }
    assert_includes set_cookie, "httponly"
    assert_includes set_cookie, "samesite=strict"
    assert_includes set_cookie, "path=/"

    # Subsequent requests use only the cookie (no Authorization header).
    session.get "/", {}, host
    assert_equal 200, session.last_response.status
    assert_includes session.last_response.body, '<meta name="csrf-token"'

    session.get "/app.js", {}, host
    assert_equal 200, session.last_response.status

    session.get "/health", {}, host
    assert_equal 200, session.last_response.status

    sse_session = @session_manager.create(id: "sess_auth")
    env = Rack::MockRequest.env_for(
      "/sessions/#{sse_session.id}/events",
      "HTTP_HOST" => "127.0.0.1:4567",
      "HTTP_COOKIE" => cookie
    )
    status, headers, body = server.rack_app.call(env)
    assert_equal 200, status
    assert_equal "text/event-stream; charset=utf-8", headers["content-type"]
    sse_session.broadcaster.close
    frames = body.map { |chunk| chunk }
    assert_includes frames.join, ": connected\n\n"
  end

  def test_missing_invalid_and_tampered_credentials_return_401
    server = build_server
    session = rack_session(server.rack_app)
    host = { "HTTP_HOST" => "127.0.0.1:4567" }

    ["/", "/app.js", "/health", "/sessions/sess_auth/events"].each do |path|
      session.get path, {}, host
      assert_equal 401, session.last_response.status, "expected 401 for #{path} without credential"
    end

    session.get "/", {}, host.merge("HTTP_AUTHORIZATION" => "Bearer wrong-token")
    assert_equal 401, session.last_response.status

    # Token in query string is deliberately not accepted (avoids URL/log leaks).
    session.get "/?token=#{TOKEN}", {}, host
    assert_equal 401, session.last_response.status

    session.get "/", {}, host.merge("HTTP_AUTHORIZATION" => "Bearer #{TOKEN}")
    valid_cookie = auth_cookie(session.last_response)
    refute_nil valid_cookie

    tampered = valid_cookie[0...-1] + (valid_cookie.end_with?("a") ? "b" : "a")
    session.get "/", {}, host.merge("HTTP_COOKIE" => tampered)
    assert_equal 401, session.last_response.status
  end

  def test_browser_login_form_exchanges_token_for_cookie_with_csrf
    server = build_server
    session = rack_session(server.rack_app)
    host = { "HTTP_HOST" => "127.0.0.1:4567" }

    session.get "/", {}, host.merge("HTTP_ACCEPT" => "text/html,application/xhtml+xml")
    assert_equal 401, session.last_response.status
    assert_includes session.last_response.body, 'action="/auth"'
    refute_includes session.last_response.body, TOKEN
    csrf = session.last_response.body[/name="csrf" value="([^"]+)"/, 1]
    refute_nil csrf

    session.post "/auth", { "csrf" => csrf, "token" => "wrong" }, host
    assert_equal 401, session.last_response.status
    assert_nil auth_cookie(session.last_response)

    csrf = session.last_response.body[/name="csrf" value="([^"]+)"/, 1]
    refute_nil csrf
    session.post "/auth", { "csrf" => csrf, "token" => TOKEN }, host
    assert_equal 303, session.last_response.status
    assert_equal "/", session.last_response.headers["location"]
    refute_nil auth_cookie(session.last_response)

    session.get "/", {}, host
    assert_equal 200, session.last_response.status

    # Cookie auth still requires Roda's CSRF token for state-mutating requests.
    session.post "/sessions/does_not_exist/turns", JSON.generate(prompt: "hello"),
                 host.merge("CONTENT_TYPE" => "application/json")
    assert_equal 403, session.last_response.status

    session.get "/", {}, host
    csrf_token = session.last_response.body[/<meta name="csrf-token" content="([^"]+)"/, 1]
    session.post "/sessions/does_not_exist/turns", JSON.generate(prompt: "hello"),
                 host.merge("CONTENT_TYPE" => "application/json", "HTTP_X_CSRF_TOKEN" => csrf_token)
    assert_equal 404, session.last_response.status
  end

  def test_auth_cookie_requires_csrf_and_origin_on_login_post
    server = build_server
    session = rack_session(server.rack_app)
    host = { "HTTP_HOST" => "127.0.0.1:4567" }

    session.get "/auth", {}, host
    refute_nil session.last_response.body[/name="csrf" value="([^"]+)"/, 1]

    session.post "/auth", { "csrf" => "forged", "token" => TOKEN }, host
    assert_equal 401, session.last_response.status

    csrf = session.last_response.body[/name="csrf" value="([^"]+)"/, 1]
    session.post "/auth", { "csrf" => csrf, "token" => TOKEN },
                 host.merge("HTTP_ORIGIN" => "http://evil.example.com")
    assert_equal 401, session.last_response.status

    csrf = session.last_response.body[/name="csrf" value="([^"]+)"/, 1]
    session.post "/auth", { "csrf" => csrf, "token" => TOKEN },
                 host.merge("rack.url_scheme" => "https", "HTTP_HOST" => "127.0.0.1:443",
                            "HTTP_ORIGIN" => "https://127.0.0.1")
    assert_equal 303, session.last_response.status
  end

  # #58: failed login/bearer attempts are throttled per client IP after a
  # small threshold; a successful login resets the counter for that IP.
  def csrf_for(session, host_env)
    session.get "/auth", {}, host_env
    session.last_response.body[/name="csrf" value="([^"]+)"/, 1]
  end

  def test_repeated_failed_logins_trigger_429
    server = build_server
    session = rack_session(server.rack_app)
    host = { "HTTP_HOST" => "127.0.0.1:4567", "REMOTE_ADDR" => "203.0.113.10" }

    Rubik::Web::Server::BrowserAuth::FAILED_LOGIN_LIMIT.times do
      csrf = csrf_for(session, host)
      session.post "/auth", { "csrf" => csrf, "token" => "wrong-token" }, host
      assert_equal 401, session.last_response.status
    end

    csrf = csrf_for(session, host)
    session.post "/auth", { "csrf" => csrf, "token" => "wrong-token" }, host
    assert_equal 429, session.last_response.status
    assert_includes session.last_response.body, "Too Many Requests"

    csrf = csrf_for(session, host)
    session.post "/auth", { "csrf" => csrf, "token" => TOKEN }, host
    assert_equal 429, session.last_response.status
  end

  def test_repeated_failed_bearers_trigger_429
    server = build_server
    session = rack_session(server.rack_app)
    host = { "HTTP_HOST" => "127.0.0.1:4567", "REMOTE_ADDR" => "203.0.113.11" }

    Rubik::Web::Server::BrowserAuth::FAILED_LOGIN_LIMIT.times do
      session.get "/", {}, host.merge("HTTP_AUTHORIZATION" => "Bearer wrong-token")
      assert_equal 401, session.last_response.status
    end

    session.get "/", {}, host.merge("HTTP_AUTHORIZATION" => "Bearer wrong-token")
    assert_equal 429, session.last_response.status

    session.get "/", {}, host.merge("HTTP_AUTHORIZATION" => "Bearer #{TOKEN}")
    assert_equal 429, session.last_response.status
  end

  def test_successful_login_resets_failed_counter
    server = build_server
    session = rack_session(server.rack_app)
    host = { "HTTP_HOST" => "127.0.0.1:4567", "REMOTE_ADDR" => "203.0.113.12" }

    (Rubik::Web::Server::BrowserAuth::FAILED_LOGIN_LIMIT - 1).times do
      csrf = csrf_for(session, host)
      session.post "/auth", { "csrf" => csrf, "token" => "wrong-token" }, host
      assert_equal 401, session.last_response.status
    end

    csrf = csrf_for(session, host)
    session.post "/auth", { "csrf" => csrf, "token" => TOKEN }, host
    assert_equal 303, session.last_response.status

    (Rubik::Web::Server::BrowserAuth::FAILED_LOGIN_LIMIT - 1).times do
      csrf = csrf_for(session, host)
      session.post "/auth", { "csrf" => csrf, "token" => "wrong-token" }, host
      assert_equal 401, session.last_response.status
    end

    csrf = csrf_for(session, host)
    session.post "/auth", { "csrf" => csrf, "token" => "wrong-token" }, host
    assert_equal 401, session.last_response.status
  end

  # #79: forged CSRF/Origin POSTs must not accrue throttle failures for a
  # shared NAT IP, so legitimate logins and Bearer requests still succeed.
  def test_forged_origin_and_csrf_posts_do_not_throttle_login_or_bearer
    server = build_server
    session = rack_session(server.rack_app)
    host = { "HTTP_HOST" => "127.0.0.1:4567", "REMOTE_ADDR" => "203.0.113.40" }
    attempts = Rubik::Web::Server::BrowserAuth::FAILED_LOGIN_LIMIT + 3

    attempts.times do |index|
      csrf = csrf_for(session, host)
      if index.even?
        session.post "/auth", { "csrf" => csrf, "token" => TOKEN },
                     host.merge("HTTP_ORIGIN" => "http://evil.example.com")
      else
        session.post "/auth", { "csrf" => "forged", "token" => TOKEN }, host
      end
      assert_equal 401, session.last_response.status
    end
    csrf = csrf_for(session, host)
    session.post "/auth", { "csrf" => csrf, "token" => TOKEN }, host
    assert_equal 303, session.last_response.status

    session.get "/health", {}, host.merge("HTTP_AUTHORIZATION" => "Bearer #{TOKEN}")
    assert_equal 200, session.last_response.status
  end

  def test_csrf_and_origin_rejections_do_not_record_failed_attempts
    auth = build_browser_auth
    session = rack_session(auth)
    host = { "HTTP_HOST" => "127.0.0.1:4567", "REMOTE_ADDR" => "203.0.113.42" }
    entries = failed_attempts_of(auth)

    csrf_for(session, host)
    session.post "/auth", { "csrf" => "forged", "token" => TOKEN }, host
    assert_equal 401, session.last_response.status
    assert_empty entries

    csrf = csrf_for(session, host)
    session.post "/auth", { "csrf" => csrf, "token" => TOKEN },
                 host.merge("HTTP_ORIGIN" => "http://evil.example.com")
    assert_equal 401, session.last_response.status
    assert_empty entries

    csrf = csrf_for(session, host)
    session.post "/auth", { "csrf" => csrf, "token" => "wrong-token" },
                 host.merge("HTTP_ORIGIN" => "http://127.0.0.1:4567")
    assert_equal 401, session.last_response.status
    assert_equal 1, entries.size, "only a wrong token with valid CSRF/Origin should accrue a failure"
  end

  def test_wrong_token_with_valid_csrf_and_origin_still_throttles
    server = build_server
    session = rack_session(server.rack_app)
    host = { "HTTP_HOST" => "127.0.0.1:4567", "REMOTE_ADDR" => "203.0.113.41" }

    Rubik::Web::Server::BrowserAuth::FAILED_LOGIN_LIMIT.times do
      csrf = csrf_for(session, host)
      session.post "/auth", { "csrf" => csrf, "token" => "wrong-token" },
                   host.merge("HTTP_ORIGIN" => "http://127.0.0.1:4567")
      assert_equal 401, session.last_response.status
    end

    csrf = csrf_for(session, host)
    session.post "/auth", { "csrf" => csrf, "token" => TOKEN },
                 host.merge("HTTP_ORIGIN" => "http://127.0.0.1:4567")
    assert_equal 429, session.last_response.status
  end

  # #79: the per-IP failure hash must stay bounded for long-running servers
  # facing failures from many distinct source addresses.
  def test_failed_attempts_table_is_bounded_and_prunes_expired_ips
    auth = build_browser_auth
    cap = Rubik::Web::BrowserAuth::MAX_FAILED_ATTEMPT_IPS
    entries = failed_attempts_of(auth)

    (cap + 25).times do |index|
      ip = "198.51.#{index / 256}.#{index % 256}"
      status, = auth.call(failed_bearer_env(ip))
      assert_equal 401, status
    end

    assert_equal cap, entries.size
    refute entries.key?("198.51.0.0"), "oldest IP should be evicted deterministically"
    assert entries.key?("198.51.#{cap / 256}.#{cap % 256}"), "newest failure should be recorded"

    # A purged IP must not be locked out by stale state.
    status, = auth.call(valid_bearer_env("198.51.0.0"))
    assert_equal 200, status

    expired = Time.now.to_i - Rubik::Web::BrowserAuth::FAILED_LOGIN_WINDOW_SECONDS - 1
    entries.each_value { |entry| entry[:window_start] = expired }
    status, = auth.call(failed_bearer_env("198.51.255.250"))
    assert_equal 401, status
    assert_equal 1, entries.size, "expired entries should be purged on the next failure"
    assert entries.key?("198.51.255.250")
  end

  def build_browser_auth
    inner = ->(_env) { [200, { "content-type" => "text/plain" }, ["ok"]] }
    Rubik::Web::BrowserAuth.new(inner, token: TOKEN)
  end

  def failed_bearer_env(ip)
    Rack::MockRequest.env_for("/", "REMOTE_ADDR" => ip, "HTTP_AUTHORIZATION" => "Bearer wrong-token")
  end

  def valid_bearer_env(ip)
    Rack::MockRequest.env_for("/", "REMOTE_ADDR" => ip, "HTTP_AUTHORIZATION" => "Bearer #{TOKEN}")
  end

  def failed_attempts_of(auth)
    auth.instance_variable_get(:@failed_attempts)
  end

  def test_https_sets_secure_cookie
    server = build_server
    env = Rack::MockRequest.env_for("/", "rack.url_scheme" => "https", "HTTP_HOST" => "127.0.0.1:4567",
                                         "HTTP_AUTHORIZATION" => "Bearer #{TOKEN}")

    _status, headers, _body = server.rack_app.call(env)
    set_cookie = cookie_for(headers, Rubik::Web::Server::BrowserAuth::COOKIE_NAME)
    assert_includes set_cookie, "secure"
    assert_includes cookie_for(headers, "roda.session"), "secure"
  end

  def test_trusted_forwarded_proto_sets_secure_cookies_and_allows_https_login_origin
    server = build_server(trust_forwarded_proto: true)
    session = rack_session(server.rack_app)
    proxied = { "HTTP_HOST" => "127.0.0.1:443", "HTTP_X_FORWARDED_PROTO" => " https , http " }

    session.get "/", {}, proxied.merge("HTTP_AUTHORIZATION" => "Bearer #{TOKEN}")
    assert_equal 200, session.last_response.status
    assert_includes cookie_for(session.last_response, Rubik::Web::Server::BrowserAuth::COOKIE_NAME), "secure"
    assert_includes cookie_for(session.last_response, "roda.session"), "secure"

    session.get "/auth", {}, proxied
    assert_equal 401, session.last_response.status
    csrf_cookie = cookie_for(session.last_response, Rubik::Web::Server::BrowserAuth::CSRF_COOKIE_NAME)
    assert_includes csrf_cookie, "secure"
    csrf = session.last_response.body[/name="csrf" value="([^"]+)"/, 1]
    refute_nil csrf

    # Rack::Test's cookie jar withholds Secure cookies on its default http URI;
    # send the cookie explicitly to simulate the browser's HTTPS round-trip.
    session.post "/auth", { "csrf" => csrf, "token" => TOKEN },
                 proxied.merge("HTTP_ORIGIN" => "https://127.0.0.1", "HTTP_COOKIE" => csrf_cookie.split(";").first)
    assert_equal 303, session.last_response.status
    assert_includes cookie_for(session.last_response, Rubik::Web::Server::BrowserAuth::COOKIE_NAME), "secure"
  end

  def test_untrusted_forwarded_proto_is_ignored_for_cookies_and_origin
    server = build_server
    session = rack_session(server.rack_app)
    host = { "HTTP_HOST" => "127.0.0.1:4567", "HTTP_X_FORWARDED_PROTO" => "https" }

    session.get "/", {}, host.merge("HTTP_AUTHORIZATION" => "Bearer #{TOKEN}")
    assert_equal 200, session.last_response.status
    refute_includes cookie_for(session.last_response, Rubik::Web::Server::BrowserAuth::COOKIE_NAME), "secure"
    refute_includes cookie_for(session.last_response, "roda.session"), "secure"

    csrf = csrf_for(session, host)
    session.post "/auth", { "csrf" => csrf, "token" => TOKEN },
                 host.merge("HTTP_ORIGIN" => "https://127.0.0.1:4567")
    assert_equal 401, session.last_response.status
    assert_nil auth_cookie(session.last_response)
  end

  def test_untrusted_forwarded_ssl_and_https_headers_do_not_set_secure_cookies
    server = build_server(trust_forwarded_proto: true)
    host = { "HTTP_HOST" => "127.0.0.1:4567", "HTTP_X_FORWARDED_SSL" => "on", "HTTPS" => "on" }

    env = Rack::MockRequest.env_for("/", host.merge("HTTP_AUTHORIZATION" => "Bearer #{TOKEN}"))
    _status, headers, _body = server.rack_app.call(env)
    refute_includes cookie_for(headers, Rubik::Web::Server::BrowserAuth::COOKIE_NAME), "secure"
    refute_includes cookie_for(headers, "roda.session"), "secure"
  end

  def test_trusted_forwarded_proto_uses_first_hop_only
    server = build_server(trust_forwarded_proto: true)
    session = rack_session(server.rack_app)
    host = { "HTTP_HOST" => "127.0.0.1:4567", "HTTP_X_FORWARDED_PROTO" => "http, https" }

    session.get "/", {}, host.merge("HTTP_AUTHORIZATION" => "Bearer #{TOKEN}")
    assert_equal 200, session.last_response.status
    refute_includes cookie_for(session.last_response, Rubik::Web::Server::BrowserAuth::COOKIE_NAME), "secure"
    refute_includes cookie_for(session.last_response, "roda.session"), "secure"

    csrf = csrf_for(session, host)
    session.post "/auth", { "csrf" => csrf, "token" => TOKEN },
                 host.merge("HTTP_ORIGIN" => "https://127.0.0.1:4567")
    assert_equal 401, session.last_response.status
  end

  def test_direct_https_remains_secure_when_forwarded_proto_trust_is_enabled
    server = build_server(trust_forwarded_proto: true)
    env = Rack::MockRequest.env_for("/", "rack.url_scheme" => "https", "HTTP_HOST" => "127.0.0.1:4567",
                                         "HTTP_X_FORWARDED_PROTO" => "http",
                                         "HTTP_AUTHORIZATION" => "Bearer #{TOKEN}")

    _status, headers, _body = server.rack_app.call(env)
    assert_includes cookie_for(headers, Rubik::Web::Server::BrowserAuth::COOKIE_NAME), "secure"
    assert_includes cookie_for(headers, "roda.session"), "secure"
  end

  def test_wildcard_bind_permits_local_interface_hosts_but_not_spoofed_hosts
    server = build_server(host: "0.0.0.0")
    session = rack_session(server.rack_app)
    auth = { "HTTP_AUTHORIZATION" => "Bearer #{TOKEN}" }
    local_ip = Socket.ip_address_list.find { |addr| addr.ipv4? && !addr.ipv4_loopback? }&.ip_address

    refute_nil local_ip, "expected a non-loopback IPv4 interface for this test"
    session.get "/health", {}, auth.merge("HTTP_HOST" => "#{local_ip}:4567")
    assert_equal 200, session.last_response.status

    session.get "/health", {}, auth.merge("HTTP_HOST" => "evil.example.com:4567")
    assert_equal 403, session.last_response.status

    loopback_server = Rubik::Web::Server.new(host: "127.0.0.1", root: @tmpdir, session_manager: @session_manager)
    loopback_session = rack_session(loopback_server.rack_app)
    loopback_session.get "/health", {}, { "HTTP_HOST" => "#{local_ip}:4567" }
    assert_equal 403, loopback_session.last_response.status
  end

  def test_restarting_server_resets_shutdown_flag
    calls = 0
    inner_app = ->(_env) { [200, { "content-type" => "text/plain" }, ["ok"]] }
    server = Rubik::Web::Server.new(app: inner_app, host: "127.0.0.1", port: 0,
                                    on_shutdown: -> { calls += 1 })

    server.stop
    assert_equal 1, calls

    thread = Thread.new { server.start }
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 3.0
    sleep 0.01 until server.instance_variable_get(:@puma_server) ||
                     Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

    refute_nil server.instance_variable_get(:@puma_server), "expected Puma server to boot"
    server.stop
    assert thread.join(10), "expected Puma server thread to stop cleanly"
    assert_equal 2, calls
  ensure
    server&.stop
    if thread&.alive?
      thread.kill
      thread.join(1)
    end
  end
end
