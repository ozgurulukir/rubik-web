# frozen_string_literal: true

require_relative "test_helper"

class TestServer < Minitest::Test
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
