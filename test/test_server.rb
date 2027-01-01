# frozen_string_literal: true

require "minitest/mock"
require "open3"
require "socket"

require_relative "test_helper"

class TestServer < Minitest::Test
  STRONG_REMOTE_TOKEN = "aB3!kP9#mQ2@vX7z"

  def test_accepts_loopback_hosts_by_default
    ["127.0.0.1", "localhost", "::1", "[::1]"].each do |host|
      server = Rubik::Web::Server.new(host: host, port: 4567)

      assert_predicate server, :loopback?
      assert_equal host, server.host
    end
  end

  def test_default_server_permits_loopback_and_blocks_other_hosts
    server = Rubik::Web::Server.new(host: "127.0.0.1", port: 4567)
    session = Rack::Test::Session.new(Rack::MockSession.new(server.rack_app))

    session.get "/health", {}, { "HTTP_HOST" => "localhost:4567" }
    assert_equal 200, session.last_response.status

    session.get "/health", {}, { "HTTP_HOST" => "evil.example.com:4567" }
    assert_equal 403, session.last_response.status
  ensure
    server&.stop
  end

  def test_server_permitted_hosts_never_empty_for_remote_bind
    server = Rubik::Web::Server.new(
      host: "192.168.1.50",
      port: 8080,
      allow_remote: true,
      auth_token: "super-secret-token"
    )
    hosts = server.send(:permitted_hosts)

    refute_empty hosts
    assert_includes hosts, "192.168.1.50"
    assert_includes hosts, "localhost"
  ensure
    server&.stop
  end

  def test_rejects_non_loopback_host_without_allow_remote
    error = assert_raises(ArgumentError) do
      Rubik::Web::Server.new(host: "0.0.0.0", port: 4567)
    end

    assert_includes error.message, "non-loopback"
  end

  def test_rejects_non_loopback_host_without_auth_token
    error = assert_raises(ArgumentError) do
      Rubik::Web::Server.new(host: "0.0.0.0", port: 4567, allow_remote: true, auth_token: "  ")
    end

    assert_includes error.message, "authentication token"
  end

  # #58: a token configured for non-loopback/remote use must meet minimum
  # length and diversity; the error must name the requirements without
  # echoing the weak token itself.
  def test_rejects_weak_auth_token_for_remote_bind
    ["a", "ab", "password123", "123456789012345", "aaaaaaaaaaaaaaaa",
     "1234567890123456", "abcdefghijklmnop", "AAAAAAAAAAAAAAAA!!!!"].each do |weak|
      error = assert_raises(ArgumentError) do
        Rubik::Web::Server.new(host: "0.0.0.0", port: 4567, allow_remote: true, auth_token: weak)
      end

      assert_includes error.message, "auth_token"
      assert_includes error.message, "too weak"
      assert_includes error.message, Rubik::Web::Server::MIN_REMOTE_TOKEN_LENGTH.to_s
      assert_includes error.message, Rubik::Web::Server::MIN_REMOTE_TOKEN_DISTINCT_CHARS.to_s
      assert_includes error.message, Rubik::Web::Server::MIN_REMOTE_TOKEN_CHAR_CLASSES.to_s
      refute_includes error.message, weak if weak.length >= 16
    end
  end

  def test_accepts_minimum_length_auth_token_for_remote_bind
    ["aB3!kP9#mQ2@vX7z", "abc12345abc12345"].each do |token|
      server = Rubik::Web::Server.new(
        host: "0.0.0.0", port: 8080, allow_remote: true, auth_token: token
      )

      refute_predicate server, :loopback?
    ensure
      server&.stop
    end
  end

  def test_wildcard_bind_excludes_ipv4_link_local_unspecified_and_broadcast
    addrs = [
      Addrinfo.tcp("192.168.1.50", 0),
      Addrinfo.tcp("169.254.169.254", 0),
      Addrinfo.tcp("169.254.1.1", 0),
      Addrinfo.tcp("255.255.255.255", 0),
      Addrinfo.tcp("0.0.0.0", 0),
      Addrinfo.tcp("127.0.0.1", 0)
    ]
    hosts = Socket.stub(:ip_address_list, addrs) do
      Rubik::Web::Server.new(host: "0.0.0.0", port: 8080, allow_remote: true,
                             auth_token: STRONG_REMOTE_TOKEN).send(:interface_hosts)
    end

    assert_equal ["192.168.1.50"], hosts
  end

  def test_wildcard_bind_permitted_hosts_exclude_unsafe_hosts
    addrs = [
      Addrinfo.tcp("192.168.1.50", 0),
      Addrinfo.tcp("169.254.169.254", 0),
      Addrinfo.tcp("255.255.255.255", 0),
      Addrinfo.tcp("0.0.0.0", 0)
    ]
    Socket.stub(:ip_address_list, addrs) do
      ["0.0.0.0", "169.254.1.1", "255.255.255.255"].each do |unsafe_host|
        server = Rubik::Web::Server.new(host: unsafe_host, port: 8080, allow_remote: true,
                                        auth_token: STRONG_REMOTE_TOKEN)
        hosts = server.send(:permitted_hosts)
        refute_includes hosts, unsafe_host
        refute_includes hosts, "169.254.169.254"
        refute_includes hosts, "255.255.255.255"
        assert_includes hosts, "localhost"
        assert_includes hosts, "192.168.1.50" if unsafe_host == "0.0.0.0"

        session = Rack::Test::Session.new(Rack::MockSession.new(server.rack_app))
        session.get "/health", {}, { "HTTP_HOST" => "#{unsafe_host}:8080" }
        assert_equal 403, session.last_response.status
      ensure
        server&.stop
      end
    end
  end

  def test_remote_bind_keeps_safe_configured_hosts
    ["192.168.1.50", "example.com", "2001:db8::1", "[2001:db8::1]"].each do |host|
      server = Rubik::Web::Server.new(host: host, port: 8080, allow_remote: true,
                                      auth_token: STRONG_REMOTE_TOKEN)
      hosts = server.send(:permitted_hosts)
      assert_includes hosts, host.delete_prefix("[").delete_suffix("]")
      assert_includes hosts, "localhost"
    ensure
      server&.stop
    end
  end

  def test_short_auth_token_still_allowed_on_loopback
    server = Rubik::Web::Server.new(host: "127.0.0.1", port: 4567, auth_token: "short")
    session = Rack::Test::Session.new(Rack::MockSession.new(server.rack_app))

    session.get "/health", {}, { "HTTP_HOST" => "127.0.0.1:4567",
                                 "HTTP_AUTHORIZATION" => "Bearer short" }
    assert_equal 200, session.last_response.status
  ensure
    server&.stop
  end

  # #44: an explicitly supplied empty/whitespace token must fail loudly
  # instead of silently degrading to no-auth. Omitted (nil) token remains
  # the documented loopback no-auth mode.
  def test_rejects_explicitly_blank_auth_token_on_loopback
    ["", "  ", "\t\n"].each do |blank|
      error = assert_raises(ArgumentError) do
        Rubik::Web::Server.new(host: "127.0.0.1", port: 4567, auth_token: blank)
      end

      assert_includes error.message, "auth_token"
      assert_includes error.message, "empty"
    end
  end

  def test_omitted_auth_token_allows_loopback_no_auth
    server = Rubik::Web::Server.new(host: "127.0.0.1", port: 4567)

    assert_predicate server, :loopback?
  ensure
    server&.stop
  end

  def test_rejects_blank_browser_auth_token
    inner_app = ->(_env) { [200, {}, ["ok"]] }

    ["", "  ", "\t"].each do |blank|
      error = assert_raises(ArgumentError) do
        Rubik::Web::BrowserAuth.new(inner_app, token: blank)
      end

      assert_includes error.message, "empty or whitespace-only"
    end
  end

  def test_cli_fails_loudly_on_empty_env_token
    output, status = run_cli_with_token("")

    refute status.success?, "expected CLI to exit non-zero, got:\n#{output}"
    assert_includes output, "empty or whitespace-only"
  end

  def test_cli_fails_loudly_on_whitespace_env_token
    output, status = run_cli_with_token("   ")

    refute status.success?, "expected CLI to exit non-zero, got:\n#{output}"
    assert_includes output, "empty or whitespace-only"
  end

  def run_cli_with_token(token)
    # Preserve Bundler/Gem environment so vendor/bundle resolves in CI while
    # stripping unrelated env vars (including any caller RUBIK_WEB_TOKEN).
    env = ENV.to_h.select { |k, _| k.start_with?("BUNDLE_", "GEM_") || k == "HOME" || k == "PATH" }
    env["RUBIK_WEB_TOKEN"] = token
    env["BUNDLE_GEMFILE"] = File.expand_path("../Gemfile", __dir__)
    bin = File.expand_path("../bin/rubik-web", __dir__)
    Open3.capture2e(env, RbConfig.ruby, "-rbundler/setup", "-Ilib", bin, "--host", "127.0.0.1",
                    unsetenv_others: true)
  end

  def test_accepts_non_loopback_host_with_allow_remote_and_token
    server = Rubik::Web::Server.new(
      host: "0.0.0.0",
      port: 8080,
      allow_remote: true,
      auth_token: "super-secret-token"
    )

    refute_predicate server, :loopback?
    assert_equal "http://0.0.0.0:8080", server.url
  end

  def test_remote_server_permits_configured_host_and_rejects_spoofed_hosts
    server = Rubik::Web::Server.new(
      host: "192.168.1.50",
      port: 8080,
      allow_remote: true,
      auth_token: "super-secret-token"
    )
    session = Rack::Test::Session.new(Rack::MockSession.new(server.rack_app))
    auth = { "HTTP_AUTHORIZATION" => "Bearer super-secret-token" }

    session.get "/health", {}, auth.merge("HTTP_HOST" => "192.168.1.50:8080")
    assert_equal 200, session.last_response.status

    session.get "/health", {}, auth.merge("HTTP_HOST" => "localhost:8080")
    assert_equal 200, session.last_response.status

    session.get "/health", {}, auth.merge("HTTP_HOST" => "evil.example.com:8080")
    assert_equal 403, session.last_response.status
  ensure
    server&.stop
  end

  def test_stop_invokes_shutdown_callback_once
    calls = 0
    server = Rubik::Web::Server.new(on_shutdown: -> { calls += 1 })

    server.stop
    server.stop

    assert_equal 1, calls
  end

  def test_bearer_auth_rejects_missing_and_invalid_tokens_and_allows_valid_token
    inner_app = ->(_env) { [200, { "content-type" => "text/plain" }, ["ok"]] }
    server = Rubik::Web::Server.new(
      app: inner_app,
      host: "0.0.0.0",
      port: 8080,
      allow_remote: true,
      auth_token: "super-secret-token"
    )
    session = Rack::Test::Session.new(Rack::MockSession.new(server.rack_app))
    host = { "HTTP_HOST" => "127.0.0.1:8080" }

    session.get "/", {}, host
    assert_equal 401, session.last_response.status

    session.get "/", {}, host.merge("HTTP_AUTHORIZATION" => "Bearer wrong-token")
    assert_equal 401, session.last_response.status

    session.get "/", {}, host.merge("HTTP_AUTHORIZATION" => "Bearer super-secret-token")
    assert_equal 200, session.last_response.status
    assert_equal "ok", session.last_response.body
  end

  def test_custom_app_without_token_enforces_host_authorization
    inner_app = ->(_env) { [200, { "content-type" => "text/plain" }, ["ok"]] }
    server = Rubik::Web::Server.new(app: inner_app, host: "127.0.0.1", port: 4567)
    session = Rack::Test::Session.new(Rack::MockSession.new(server.rack_app))

    session.get "/", {}, { "HTTP_HOST" => "127.0.0.1:4567" }
    assert_equal 200, session.last_response.status
    assert_equal "ok", session.last_response.body

    session.get "/", {}, { "HTTP_HOST" => "evil.example.com:4567" }
    assert_equal 403, session.last_response.status
  ensure
    server&.stop
  end

  def test_custom_app_auth_login_page_enforces_host_authorization
    inner_app = ->(_env) { [200, { "content-type" => "text/plain" }, ["ok"]] }
    server = Rubik::Web::Server.new(app: inner_app, host: "0.0.0.0", port: 8080,
                                    allow_remote: true, auth_token: STRONG_REMOTE_TOKEN)
    session = Rack::Test::Session.new(Rack::MockSession.new(server.rack_app))

    session.get "/auth", {}, { "HTTP_HOST" => "evil.example.com:8080" }
    assert_equal 403, session.last_response.status
  ensure
    server&.stop
  end

  def test_stop_during_start_setup_does_not_run_puma
    port = free_local_port
    calls = 0
    inner_app = ->(_env) { [200, { "content-type" => "text/plain" }, ["ok"]] }
    server = Rubik::Web::Server.new(app: inner_app, host: "127.0.0.1", port: port,
                                    on_shutdown: -> { calls += 1 })
    puma_new = Puma::Server.method(:new)
    io_pipe = IO.method(:pipe)
    run_called = false
    listener_called = false
    stop_injected = false

    Puma::Server.stub(:new, lambda do |*args, **kwargs|
      puma = puma_new.call(*args, **kwargs)
      puma.define_singleton_method(:add_tcp_listener) do |*_|
        listener_called = true
      end
      puma.define_singleton_method(:run) { |*_| run_called = true }
      puma
    end) do
      IO.stub(:pipe, lambda do
        # Stop lands in the window between Puma::Server.new and the
        # synchronized listener/run section: neither may run.
        unless stop_injected
          stop_injected = true
          server.stop
        end
        io_pipe.call
      end) { server.start }
    end

    assert stop_injected
    refute listener_called, "no listener may be bound after stop disposed the server"
    refute run_called, "Puma must not run after stop disposed the server"
    assert_nil server.instance_variable_get(:@puma_server)
    assert_equal 1, calls
    TCPServer.new("127.0.0.1", port).close
  ensure
    server&.stop
  end

  def test_stop_during_listener_setup_releases_port
    port = free_local_port
    calls = 0
    inner_app = ->(_env) { [200, { "content-type" => "text/plain" }, ["ok"]] }
    server = Rubik::Web::Server.new(app: inner_app, host: "127.0.0.1", port: port,
                                    on_shutdown: -> { calls += 1 })
    puma_new = Puma::Server.method(:new)
    stop_thread = nil

    Puma::Server.stub(:new, lambda do |*args, **kwargs|
      puma = puma_new.call(*args, **kwargs)
      original_add_listener = puma.method(:add_tcp_listener)
      puma.define_singleton_method(:add_tcp_listener) do |*listener_args|
        # A concurrent stop cannot re-enter @shutdown_mutex on this thread;
        # it waits until the synchronized listener + run section completes.
        stop_thread = Thread.new { server.stop }
        original_add_listener.call(*listener_args)
      end
      puma
    end) { server.start }

    assert stop_thread&.join(10), "expected concurrent stop to finish"
    assert_equal 1, calls
    rebound = TCPServer.new("127.0.0.1", port)
    rebound.close
  ensure
    server&.stop
    if stop_thread&.alive?
      stop_thread.kill
      stop_thread.join(1)
    end
  end

  def free_local_port
    TCPServer.open("127.0.0.1", 0) { |socket| socket.addr[1] }
  end

  def test_start_and_stop_boot_puma_server
    inner_app = ->(_env) { [200, { "content-type" => "text/plain" }, ["ok"]] }
    shutdown_called = false
    server = Rubik::Web::Server.new(
      app: inner_app,
      host: "127.0.0.1",
      port: 0,
      on_shutdown: -> { shutdown_called = true }
    )

    thread = Thread.new { server.start }
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 3.0
    sleep 0.01 until server.instance_variable_get(:@puma_server) ||
                     Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

    refute_nil server.instance_variable_get(:@puma_server), "expected Puma server to boot"
    server.stop
    assert thread.join(10), "expected Puma server thread to stop cleanly"
    assert shutdown_called
  ensure
    server&.stop
    if thread&.alive?
      thread.kill
      thread.join(1)
    end
  end

  def test_rejects_out_of_range_and_non_integer_ports
    [-1, 65_536, "not-a-port"].each do |invalid_port|
      error = assert_raises(ArgumentError) do
        Rubik::Web::Server.new(port: invalid_port)
      end

      assert_includes error.message, "port"
    end
  end

  def test_rejects_empty_host
    error = assert_raises(ArgumentError) do
      Rubik::Web::Server.new(host: "   ")
    end

    assert_includes error.message, "host is empty"
  end

  def test_rejects_nonexistent_root_directory
    missing_dir = File.join(Dir.tmpdir, "rubik-web-missing-#{Process.pid}-#{rand(10_000)}")

    error = assert_raises(ArgumentError) do
      Rubik::Web::Server.new(root: missing_dir)
    end

    assert_includes error.message, "does not exist"
  end

  def test_browser_command_selects_platform_launcher
    url = "http://127.0.0.1:4567"

    assert_equal ["open", url], Rubik::Web::Server.browser_command(url, host_os: "darwin23")
    assert_equal ["rundll32", "url.dll,FileProtocolHandler", url],
                 Rubik::Web::Server.browser_command(url, host_os: "mingw32")
    assert_equal ["xdg-open", url], Rubik::Web::Server.browser_command(url, host_os: "linux-gnu")
  end

  def test_start_invokes_browser_opener_when_open_browser_is_enabled
    inner_app = ->(_env) { [200, { "content-type" => "text/plain" }, ["ok"]] }
    opened_urls = []
    server = Rubik::Web::Server.new(
      app: inner_app,
      host: "127.0.0.1",
      port: 0,
      open_browser: true,
      browser_opener: ->(target_url) { opened_urls << target_url }
    )

    thread = Thread.new { server.start }
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 3.0
    sleep 0.01 until !opened_urls.empty? || Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

    assert_equal ["http://127.0.0.1:0"], opened_urls
    server.stop
    assert thread.join(10), "expected Puma server thread to stop cleanly"
  ensure
    server&.stop
    if thread&.alive?
      thread.kill
      thread.join(1)
    end
  end
end

class TestBroadcasterCloseRace < Minitest::Test
  # Injects a concurrent publish between close's pop(true) and its retry push.
  class GatedQueue
    attr_reader :started

    def initialize(capacity, gate:, on_pop:)
      @queue = Thread::SizedQueue.new(capacity)
      @gate = gate
      @on_pop = on_pop
      @started = Queue.new
      @published = Queue.new
      @gated = false
      @pop_hooked = false
    end

    def seed(item)
      @queue.push(item, true)
    end

    def push(*)
      if @gated
        @queue.push(*)
      else
        @gated = true
        @started << true
        @gate.pop
        begin
          @queue.push(*)
        ensure
          @published << true
        end
      end
    end

    def pop(*)
      item = @queue.pop(*)
      unless @pop_hooked
        @pop_hooked = true
        @on_pop.call
      end
      item
    end

    def wait_for_publish
      @published.pop
    end
  end

  def test_close_sentinel_survives_concurrent_publish
    publisher = nil
    watchdog = nil
    20.times do
      broadcaster = Rubik::Web::Broadcaster.new(capacity: 1)
      gate = Queue.new
      queue = nil
      queue = GatedQueue.new(1, gate: gate, on_pop: lambda do
        gate << true
        queue.wait_for_publish
      end)
      broadcaster.instance_variable_get(:@subscribers) << queue
      queue.seed(:fill)

      publisher = Thread.new { broadcaster.publish(event: "late") }
      refute_nil queue.started.pop(timeout: 2), "expected publisher to reach queue.push"
      watchdog = Thread.new do
        sleep 0.05
        gate << true
      end

      broadcaster.close
      publisher.join(2)
      assert_equal Rubik::Web::Broadcaster::CLOSE_SENTINEL, queue.pop(true),
                   "close sentinel must be enqueued even when publish overlaps close"
    ensure
      watchdog&.kill
      watchdog&.join(1)
      publisher&.kill
      publisher&.join(1)
    end
  end

  def test_close_sentinel_survives_publish_stress
    50.times do
      broadcaster = Rubik::Web::Broadcaster.new(capacity: 1)
      queue = broadcaster.subscribe
      broadcaster.publish(event: "seed")

      publisher = Thread.new { 20.times { broadcaster.publish(event: "chunk") } }
      closer = Thread.new { broadcaster.close }
      publisher.join(2)
      closer.join(2)

      assert_equal Rubik::Web::Broadcaster::CLOSE_SENTINEL, queue.pop(true)
    end
  end
end
