# frozen_string_literal: true

require "fileutils"
require "tmpdir"
require_relative "test_helper"
require_relative "support/scripted_provider"

# HTTP coverage for read-only /sessions/:id/{tasks,dmesg} endpoints:
# sanitization, redaction, host/auth invariants, and error handling.
class TestDiagnosticsRoutes < Minitest::Test
  include Rack::Test::Methods

  def setup
    @workspace_dir = Dir.mktmpdir("rubik-web-diag-ws-")
    @home_dir = Dir.mktmpdir("rubik-web-diag-home-")
    @snapshot_dir = Dir.mktmpdir("rubik-web-diag-snap-")
    @config = Rubik::Config.new(root_dir: @workspace_dir, home_dir: @home_dir)
    @session_manager = Rubik::Web::SessionManager.new(
      default_root_dir: @workspace_dir,
      config: @config,
      snapshot_dir: @snapshot_dir
    )
    @rack_app = Rubik::Web::App.build(session_manager: @session_manager).freeze.app
  end

  def teardown
    @session_manager&.dispose_all!
    [@workspace_dir, @home_dir, @snapshot_dir].each do |dir|
      FileUtils.rm_rf(dir) if dir && Dir.exist?(dir)
    end
  end

  def app
    @rack_app
  end

  def test_tasks_endpoint_returns_sanitized_session_tasks
    session = @session_manager.default_session
    task = session.task_manager.start("sleep 5")
    session.dmesg.log(:test, :info, "hello")

    get "/sessions/#{session.id}/tasks", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 200, last_response.status
    data = JSON.parse(last_response.body)
    assert_equal session.id, data["session_id"]
    assert_equal 1, data["tasks"].size
    assert_equal task.id, data["tasks"].first["id"]
    assert_equal "sleep 5", data["tasks"].first["command"]
    assert_equal "running", data["tasks"].first["status"]
    assert_kind_of Array, data["tasks"].first["logs"]
  end

  def test_dmesg_endpoint_redacts_secrets_and_bounds_limit
    session = @session_manager.default_session
    secret = "sk-ant-api03-#{'a' * 30}"
    5.times { |i| session.dmesg.log(:test, :warn, "line #{i} token=#{secret}") }

    get "/sessions/#{session.id}/dmesg?limit=2", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 200, last_response.status
    data = JSON.parse(last_response.body)
    assert_equal session.id, data["session_id"]
    assert_equal 2, data["entries"].size
    messages = data["entries"].map { |entry| entry["message"] }
    assert_equal ["line 3 token=***MASKED***", "line 4 token=***MASKED***"], messages
    data["entries"].each do |entry|
      refute_includes entry["message"], secret
      assert_includes entry["message"], "***MASKED***"
    end

    get "/sessions/#{session.id}/dmesg?limit=9999", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 200, last_response.status
    assert_equal 5, JSON.parse(last_response.body)["entries"].size

    get "/sessions/#{session.id}/dmesg?limit[]=1", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 200, last_response.status
    assert_equal 5, JSON.parse(last_response.body)["entries"].size
  end

  def test_tasks_endpoint_redacts_sensitive_command_and_log_text
    session = @session_manager.default_session
    secret = "sk-ant-api03-#{'b' * 30}"
    task = session.task_manager.start("echo OPENAI_API_KEY=#{secret}")
    wait_until { session.task_manager.logs(task.id).any? }

    get "/sessions/#{session.id}/tasks", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 200, last_response.status
    body = last_response.body
    refute_includes body, secret
    assert_includes body, "***MASKED***"
  end

  def test_unknown_session_returns_404
    get "/sessions/does-not-exist/tasks", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 404, last_response.status

    get "/sessions/does-not-exist/dmesg", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 404, last_response.status
  end

  def test_host_authorization_and_csrf_are_enforced
    session = @session_manager.default_session

    get "/sessions/#{session.id}/tasks", {}, { "HTTP_HOST" => "evil.example" }
    assert_equal 403, last_response.status

    get "/sessions/#{session.id}/dmesg", {}, { "HTTP_HOST" => "evil.example" }
    assert_equal 403, last_response.status

    token = fetch_csrf_token
    post "/sessions/#{session.id}/tasks", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 403, last_response.status

    post "/sessions/#{session.id}/dmesg", { "_csrf" => token }, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 404, last_response.status, "read-only endpoint must not expose a mutating route"
  end
end
