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

    session.get "/"
    assert_equal 401, session.last_response.status

    session.get "/", {}, { "HTTP_AUTHORIZATION" => "Bearer wrong-token" }
    assert_equal 401, session.last_response.status

    session.get "/", {}, { "HTTP_AUTHORIZATION" => "Bearer super-secret-token" }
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
    assert thread.join(3), "expected Puma server thread to stop cleanly"
    assert shutdown_called
  ensure
    server&.stop
    if thread&.alive?
      thread.kill
      thread.join(1)
    end
  end
end
