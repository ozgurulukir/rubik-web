# frozen_string_literal: true

require "fileutils"
require "tmpdir"
require_relative "test_helper"

class TestApp < Minitest::Test
  include Rack::Test::Methods

  def setup
    @tmpdir = Dir.mktmpdir("rubik-web-app-test")
    @snapshot_dir = File.join(@tmpdir, ".snapshots")
    @session_manager = Rubik::Web::SessionManager.new(
      default_root_dir: @tmpdir,
      snapshot_dir: @snapshot_dir
    )
    @rack_app = Rubik::Web::App.build(session_manager: @session_manager).freeze.app
  end

  def teardown
    @session_manager&.dispose_all!
    FileUtils.rm_rf(@tmpdir) if @tmpdir
  end

  def app
    @rack_app
  end

  def test_get_root_with_localhost_returns_200
    get "/", {}, { "HTTP_HOST" => "localhost:4567" }

    assert_equal 200, last_response.status
    assert_includes last_response.content_type, "text/html"
    assert_includes last_response.body, '<meta name="csrf-token"'
  end

  def test_get_root_with_ipv4_loopback_returns_200
    get "/", {}, { "HTTP_HOST" => "127.0.0.1:4567" }

    assert_equal 200, last_response.status
  end

  def test_get_root_with_ipv6_loopback_returns_200
    get "/", {}, { "HTTP_HOST" => "[::1]:4567" }

    assert_equal 200, last_response.status
  end

  def test_invalid_host_header_returns_403
    get "/", {}, { "HTTP_HOST" => "evil.com" }

    assert_equal 403, last_response.status
  end

  def test_spoofed_suffix_host_header_returns_403
    get "/", {}, { "HTTP_HOST" => "localhost.evil.com" }

    assert_equal 403, last_response.status
  end

  def test_build_rejects_empty_permitted_hosts
    error = assert_raises(ArgumentError) do
      Rubik::Web::App.build(session_manager: @session_manager, permitted_hosts: [])
    end

    assert_includes error.message, "permitted_hosts is empty"
  end

  def test_build_rejects_whitespace_only_permitted_hosts
    [[""], ["   "], ["", "  "], nil].each do |hosts|
      error = assert_raises(ArgumentError) do
        Rubik::Web::App.build(session_manager: @session_manager, permitted_hosts: hosts)
      end

      assert_includes error.message, "permitted_hosts is empty"
    end
  end

  def test_build_with_explicit_host_allows_only_listed_host
    rack_app = Rubik::Web::App.build(
      session_manager: @session_manager,
      permitted_hosts: ["example.com"]
    ).freeze.app
    session = Rack::Test::Session.new(Rack::MockSession.new(rack_app))

    session.get "/health", {}, { "HTTP_HOST" => "example.com:4567" }
    assert_equal 200, session.last_response.status

    session.get "/health", {}, { "HTTP_HOST" => "evil.example.com:4567" }
    assert_equal 403, session.last_response.status

    # App.build does not union loopback hosts into an explicit list
    # (only Server#permitted_hosts does); document that actual behavior.
    session.get "/health", {}, { "HTTP_HOST" => "localhost:4567" }
    assert_equal 403, session.last_response.status
  end

  def test_build_default_permits_all_loopback_hosts
    ["localhost:4567", "127.0.0.1:4567", "[::1]:4567"].each do |host|
      get "/health", {}, { "HTTP_HOST" => host }

      assert_equal 200, last_response.status, "expected #{host} to be permitted"
    end
  end

  def test_post_without_csrf_token_returns_403
    session = @session_manager.default_session
    post "/sessions/#{session.id}/cancel", {}, { "HTTP_HOST" => "localhost:4567" }

    assert_equal 403, last_response.status
  end

  def test_post_with_invalid_csrf_token_returns_403
    session = @session_manager.default_session
    post "/sessions/#{session.id}/cancel", { "_csrf" => "invalid-token" }, { "HTTP_HOST" => "localhost:4567" }

    assert_equal 403, last_response.status
  end

  def test_post_with_valid_csrf_token_returns_200
    token = fetch_csrf_token(host: "localhost:4567")

    session = @session_manager.default_session
    post "/sessions/#{session.id}/cancel", { "_csrf" => token }, { "HTTP_HOST" => "localhost:4567" }
    assert_equal 200, last_response.status
    assert_includes last_response.body, '"cancelled":false'
  end

  def test_mutating_route_with_non_object_json_root_returns_201_not_500
    token = fetch_csrf_token(host: "localhost:4567")
    headers = {
      "HTTP_HOST" => "localhost:4567",
      "CONTENT_TYPE" => "application/json",
      "HTTP_X_CSRF_TOKEN" => token
    }

    ["[]", "[1, 2]", '"foo"', "123", "null", "true", "false"].each do |body|
      post "/sessions", body, headers

      assert_equal 201, last_response.status,
                   "expected 201 for JSON root #{body}, got #{last_response.status}: #{last_response.body}"
      assert JSON.parse(last_response.body)["session_id"]
    end
  end

  def test_mutating_route_with_malformed_json_returns_400
    token = fetch_csrf_token(host: "localhost:4567")

    post "/sessions", "{not valid json", {
      "HTTP_HOST" => "localhost:4567",
      "CONTENT_TYPE" => "application/json",
      "HTTP_X_CSRF_TOKEN" => token
    }

    assert_equal 400, last_response.status
  end

  def test_get_health_returns_json_status
    get "/health", {}, { "HTTP_HOST" => "localhost:4567" }

    assert_equal 200, last_response.status
    assert_includes last_response.content_type, "application/json"
    assert_includes last_response.body, '"status":"ok"'
  end

  def test_security_headers_are_set_on_responses
    get "/health", {}, { "HTTP_HOST" => "localhost:4567" }

    assert_equal 200, last_response.status
    assert_equal "nosniff", last_response.headers["x-content-type-options"]
    assert_equal "DENY", last_response.headers["x-frame-options"]
    assert_equal "no-referrer", last_response.headers["referrer-policy"]
  end

  def test_content_security_policy_header_is_set_on_root
    get "/", {}, { "HTTP_HOST" => "localhost:4567" }

    assert_equal 200, last_response.status
    csp = last_response.headers["content-security-policy"]
    refute_nil csp
    assert_includes csp, "default-src 'self'"
    assert_includes csp, "script-src 'self'"
    assert_includes csp, "style-src 'self'"
    assert_includes csp, "img-src 'self' data:"
    refute_includes csp, "https:"
    assert_includes csp, "connect-src 'self'"
    assert_includes csp, "form-action 'self'"
    assert_includes csp, "worker-src 'self'"
    assert_includes csp, "object-src 'none'"
    assert_includes csp, "base-uri 'self'"
    assert_includes csp, "frame-ancestors 'none'"
    assert_equal Rubik::Web::ContentSecurityPolicy::VALUE, csp
  end

  def test_static_assets_have_cache_control_but_html_does_not
    get "/app.css", {}, { "HTTP_HOST" => "localhost:4567" }
    assert_equal 200, last_response.status
    assert_equal "public, max-age=0, must-revalidate", last_response.headers["cache-control"]

    get "/app.js", {}, { "HTTP_HOST" => "localhost:4567" }
    assert_equal 200, last_response.status
    assert_equal "public, max-age=0, must-revalidate", last_response.headers["cache-control"]

    get "/vendor/marked.min.js", {}, { "HTTP_HOST" => "localhost:4567" }
    assert_equal 200, last_response.status
    assert_equal "public, max-age=0, must-revalidate", last_response.headers["cache-control"]

    get "/", {}, { "HTTP_HOST" => "localhost:4567" }
    assert_equal 200, last_response.status
    assert_nil last_response.headers["cache-control"]
  end

  def test_get_session_status_returns_json_snapshot
    session = @session_manager.default_session
    get "/sessions/#{session.id}/status", {}, { "HTTP_HOST" => "localhost:4567" }

    assert_equal 200, last_response.status
    assert_includes last_response.content_type, "application/json"
    body = JSON.parse(last_response.body)
    assert_equal session.id, body["id"]
    assert_equal false, body["turn_active"]
    assert_equal false, body["disposed"]
    assert_equal 0, body["history_size"]
  end

  def test_get_session_status_returns_404_for_unknown_session
    get "/sessions/does_not_exist/status", {}, { "HTTP_HOST" => "localhost:4567" }

    assert_equal 404, last_response.status
  end

  def test_disposed_session_active_routes_return_410
    host = "127.0.0.1"
    env = { "HTTP_HOST" => host }
    token = fetch_csrf_token(host: host)
    headers = env.merge("HTTP_X_CSRF_TOKEN" => token)

    disposed = @session_manager.create(id: "sess_disposed_routes", root_dir: @tmpdir)
    disposed.dispose!

    [
      "/status", "/subagents", "/tasks", "/dmesg", "/models", "/goals",
      "/approvals", "/events", "/buffer", "/buffer/snapshots", "/buffer/auto_apply"
    ].each do |path|
      get "/sessions/#{disposed.id}#{path}", {}, env
      assert_equal 410, last_response.status, "Expected 410 for disposed GET #{path}"
      assert_includes last_response.content_type, "application/json"
      assert_equal "Session disposed", JSON.parse(last_response.body)["error"]
    end

    get "/sessions/#{disposed.id}/partials/tasks", {}, env
    assert_equal 410, last_response.status
    assert_includes last_response.content_type, "text/html"
    assert_equal "Session disposed", JSON.parse(last_response.headers["hx-trigger"]).dig("rubik:toast", "message")

    post_paths = [
      ["/cancel", {}],
      ["/goals/cancel", {}],
      ["/approvals/approval_1", { "decision" => "allow" }],
      ["/turns", { "prompt" => "hello" }],
      ["/model", { "model" => "test-model" }],
      ["/goals", { "goal" => "do something" }],
      ["/quality_actions", { "action" => "lint" }],
      ["/buffer/apply", {}],
      ["/buffer/discard", {}],
      ["/buffer/undo", {}],
      ["/buffer/rollback", {}],
      ["/buffer/auto_apply", { "mode" => "always" }]
    ]
    post_paths.each do |path, params|
      post "/sessions/#{disposed.id}#{path}", params, headers
      assert_equal 410, last_response.status, "Expected 410 for disposed POST #{path}"
      assert_includes last_response.content_type, "application/json"
      assert_equal "Session disposed", JSON.parse(last_response.body)["error"]
    end
  end

  def test_live_session_active_routes_remain_accessible
    session = @session_manager.default_session
    env = { "HTTP_HOST" => "127.0.0.1" }

    get "/sessions/#{session.id}/status", {}, env
    assert_equal 200, last_response.status

    get "/sessions/#{session.id}/goals", {}, env
    assert_equal 200, last_response.status

    get "/sessions/#{session.id}/buffer", {}, env
    assert_equal 200, last_response.status

    token = fetch_csrf_token(host: "127.0.0.1")
    post "/sessions/#{session.id}/cancel", {}, env.merge("HTTP_X_CSRF_TOKEN" => token)
    assert_equal 200, last_response.status
  end
end
