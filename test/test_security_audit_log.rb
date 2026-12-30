# frozen_string_literal: true

require "fileutils"
require "minitest/mock"
require "tmpdir"
require_relative "test_helper"

# Security audit logging (#65): failed/successful auth, throttling,
# CSRF rejections, host-validation rejections, and disposal with an
# active turn must emit structured single-line audit entries through
# Rubik::Log — and never leak token/cookie/secret material, query
# strings, or newline-forged fields into those lines.
class TestSecurityAuditLog < Minitest::Test
  include Rack::Test::Methods

  TOKEN = "super-secret-remote-token"
  CANARY = "sk-ant-secretvalue1234567890"

  def app
    @rack_app
  end

  def setup
    @tmpdir = Dir.mktmpdir("rubik-web-audit-test")
    @session_manager = Rubik::Web::SessionManager.new(default_root_dir: @tmpdir)
    @rack_app = Rubik::Web::App.build(session_manager: @session_manager).freeze.app
  end

  def teardown
    @session_manager&.dispose_all!
    FileUtils.rm_rf(@tmpdir) if @tmpdir
  end

  def capture_audit(&)
    captured = []
    Rubik::Log.stub(:warn, ->(subsystem, message) { captured << [subsystem, message] }, &)
    captured
  end

  def audit_lines(captured)
    captured.map { |(_subsystem, message)| message }
  end

  def assert_clean_audit(captured, *secrets)
    lines = audit_lines(captured)
    joined = lines.join("\n")
    lines.each do |line|
      assert_includes line, "[AuditLog]"
      assert_includes line, "ts="
      refute_includes line, "\n"
      refute_includes line, "\r"
    end
    secrets.each { |secret| refute_includes joined, secret }
    refute_includes joined, TOKEN
    refute_includes joined, CANARY
    lines
  end

  # --- Host validation (App stack) ---

  def test_invalid_host_header_logs_host_rejection_without_query_secrets
    lines = capture_audit do
      get "/health?token=#{CANARY}", {}, {
        "HTTP_HOST" => "evil.example.com",
        "REMOTE_ADDR" => "203.0.113.99"
      }
    end
    assert_equal 403, last_response.status
    messages = assert_clean_audit(lines)
    assert_equal 1, messages.size
    assert_includes messages[0], "event=host_validation_rejected"
    assert_includes messages[0], "result=deny"
    assert_includes messages[0], "ip=203.0.113.99"
    assert_includes messages[0], "path=/health"
  end

  # --- CSRF (App stack) ---

  def test_csrf_rejection_logs_csrf_event_only
    session = @session_manager.default_session
    lines = capture_audit do
      post "/sessions/#{session.id}/cancel", { "_csrf" => CANARY }, {
        "HTTP_HOST" => "localhost:4567",
        "REMOTE_ADDR" => "203.0.113.20"
      }
    end
    assert_equal 403, last_response.status
    messages = assert_clean_audit(lines, CANARY)
    assert_equal 1, messages.size
    assert_includes messages[0], "event=csrf_rejected"
    assert_includes messages[0], "result=deny"
    assert_includes messages[0], "method=POST"
    assert_includes messages[0], "path=/sessions/#{session.id}/cancel"
    refute_includes messages[0], "host_validation"
  end

  def test_valid_csrf_request_emits_no_audit_line
    token = fetch_csrf_token(host: "localhost:4567")
    session = @session_manager.default_session
    lines = capture_audit do
      post "/sessions/#{session.id}/cancel", { "_csrf" => token }, { "HTTP_HOST" => "localhost:4567" }
    end
    assert_equal 200, last_response.status
    assert_empty lines
  end

  # --- Auth (remote/token stack) ---

  def build_remote_server
    Rubik::Web::Server.new(
      host: "0.0.0.0", port: 4567, root: @tmpdir, allow_remote: true,
      auth_token: TOKEN, session_manager: @session_manager
    )
  end

  def rack_session(app)
    Rack::Test::Session.new(Rack::MockSession.new(app))
  end

  def csrf_for(session, host_env)
    session.get "/auth", {}, host_env
    session.last_response.body[/name="csrf" value="([^"]+)"/, 1]
  end

  def test_failed_bearer_logs_auth_failed_without_token_material
    server = build_remote_server
    session = rack_session(server.rack_app)
    lines = capture_audit do
      session.get "/", {}, {
        "HTTP_HOST" => "127.0.0.1:4567",
        "REMOTE_ADDR" => "203.0.113.30",
        "HTTP_AUTHORIZATION" => "Bearer wrong-#{CANARY}"
      }
    end
    assert_equal 401, session.last_response.status
    messages = assert_clean_audit(lines, "wrong-#{CANARY}")
    assert_equal 1, messages.size
    assert_includes messages[0], "event=auth_failed"
    assert_includes messages[0], "detail=bearer"
    assert_includes messages[0], "ip=203.0.113.30"
  end

  def test_successful_bearer_logs_auth_succeeded_without_token_or_cookie
    server = build_remote_server
    session = rack_session(server.rack_app)
    lines = capture_audit do
      session.get "/", {}, {
        "HTTP_HOST" => "127.0.0.1:4567",
        "REMOTE_ADDR" => "203.0.113.31",
        "HTTP_AUTHORIZATION" => "Bearer #{TOKEN}"
      }
    end
    assert_equal 200, session.last_response.status
    messages = assert_clean_audit(lines, "Bearer #{TOKEN}")
    assert_equal 1, messages.size
    assert_includes messages[0], "event=auth_succeeded"
    assert_includes messages[0], "result=allow"
    assert_includes messages[0], "detail=bearer"
  end

  def test_missing_credentials_logs_auth_failed
    server = build_remote_server
    session = rack_session(server.rack_app)
    lines = capture_audit do
      session.get "/health", {}, {
        "HTTP_HOST" => "127.0.0.1:4567",
        "REMOTE_ADDR" => "203.0.113.32"
      }
    end
    assert_equal 401, session.last_response.status
    messages = assert_clean_audit(lines)
    assert_equal 1, messages.size
    assert_includes messages[0], "event=auth_failed"
    assert_includes messages[0], "detail=missing_credentials"
  end

  def test_failed_and_successful_login_form_log_auth_events_without_token
    server = build_remote_server
    session = rack_session(server.rack_app)
    host = { "HTTP_HOST" => "127.0.0.1:4567", "REMOTE_ADDR" => "203.0.113.33" }

    csrf = csrf_for(session, host)
    lines = capture_audit do
      session.post "/auth", { "csrf" => csrf, "token" => "wrong-#{CANARY}" }, host
    end
    assert_equal 401, session.last_response.status
    messages = assert_clean_audit(lines, "wrong-#{CANARY}")
    assert_equal 1, messages.size
    assert_includes messages[0], "event=auth_failed"
    assert_includes messages[0], "detail=login_form"

    csrf = csrf_for(session, host)
    lines = capture_audit do
      session.post "/auth", { "csrf" => csrf, "token" => TOKEN }, host
    end
    assert_equal 303, session.last_response.status
    messages = assert_clean_audit(lines, "Bearer #{TOKEN}")
    assert_equal 1, messages.size
    assert_includes messages[0], "event=auth_succeeded"
    assert_includes messages[0], "detail=login_form"
  end

  def test_throttled_attempts_log_auth_throttled
    server = build_remote_server
    session = rack_session(server.rack_app)
    host = { "HTTP_HOST" => "127.0.0.1:4567", "REMOTE_ADDR" => "203.0.113.34" }

    Rubik::Web::Server::BrowserAuth::FAILED_LOGIN_LIMIT.times do
      session.get "/", {}, host.merge("HTTP_AUTHORIZATION" => "Bearer wrong-token")
      assert_equal 401, session.last_response.status
    end

    lines = capture_audit do
      session.get "/", {}, host.merge("HTTP_AUTHORIZATION" => "Bearer #{TOKEN}")
    end
    assert_equal 429, session.last_response.status
    messages = assert_clean_audit(lines, "Bearer #{TOKEN}")
    assert_equal 1, messages.size
    assert_includes messages[0], "event=auth_throttled"
    assert_includes messages[0], "result=deny"
  end

  def test_spoofed_host_under_auth_stack_logs_host_event_once
    server = build_remote_server
    session = rack_session(server.rack_app)
    lines = capture_audit do
      session.get "/health", {}, {
        "HTTP_HOST" => "evil.example.com:4567",
        "REMOTE_ADDR" => "203.0.113.35",
        "HTTP_AUTHORIZATION" => "Bearer #{TOKEN}"
      }
    end
    assert_equal 403, session.last_response.status
    messages = assert_clean_audit(lines, "Bearer #{TOKEN}")
    assert_equal 1, messages.size
    assert_includes messages[0], "event=host_validation_rejected"
    refute_includes messages[0], "csrf_rejected"
  end

  # --- Disposal anomaly ---

  def test_disposal_with_active_turn_logs_anomaly
    session = @session_manager.create(id: "dispose-audit", root_dir: @tmpdir)
    session.define_singleton_method(:cancel_turn) { nil }
    session.define_singleton_method(:await_worker_shutdown) { nil }
    session.instance_variable_set(:@turn_active, true)

    lines = capture_audit { session.dispose! }

    messages = assert_clean_audit(lines)
    assert_equal 1, messages.size
    assert_includes messages[0], "event=session_disposal_active_turn"
    assert_includes messages[0], "result=anomaly"
    assert_includes messages[0], "session=dispose-audit"
  end

  # --- AuditLog hardening ---

  def test_audit_log_sanitizes_newlines_queries_and_secrets
    env = {
      "REMOTE_ADDR" => "203.0.113.40",
      "REQUEST_METHOD" => "GET",
      "PATH_INFO" => "/health?token=#{CANARY}",
      "HTTP_HOST" => "evil.com\r\nFORGED event=auth_succeeded token=#{CANARY}"
    }
    lines = capture_audit do
      Rubik::Web::AuditLog.emit(
        event: :host_validation_rejected, result: :deny, env: env,
        extra: { host: env["HTTP_HOST"] }
      )
    end
    messages = assert_clean_audit(lines)
    assert_equal 1, messages.size
    assert_equal 1, messages[0].lines.count
    assert_includes messages[0], "path=/health"
    refute_includes messages[0], "FORGED "
  end

  def test_audit_log_sanitizes_equals_signs_in_crafted_host_and_path
    env = {
      "REMOTE_ADDR" => "203.0.113.42",
      "REQUEST_METHOD" => "GET",
      "PATH_INFO" => "/health/event=auth_succeeded/result=allow",
      "HTTP_HOST" => "evil.example.com/event=auth_succeeded"
    }
    lines = capture_audit do
      Rubik::Web::AuditLog.emit(
        event: :host_validation_rejected, result: :deny, env: env,
        extra: { host: env["HTTP_HOST"] }
      )
    end
    messages = assert_clean_audit(lines)
    assert_equal 1, messages.size
    assert_equal 1, messages[0].scan("event=").size
    assert_equal 1, messages[0].scan("result=").size
    assert_includes messages[0], "event=host_validation_rejected"
    assert_includes messages[0], "result=deny"
    refute_includes messages[0], "event=auth_succeeded"
    refute_includes messages[0], "result=allow"
    assert_includes messages[0], "event_auth_succeeded"
    assert_includes messages[0], "result_allow"
  end

  def test_raising_logger_never_breaks_request_handling
    status = nil
    Rubik::Log.stub(:warn, ->(_subsystem, _message) { raise "logger boom #{CANARY}" }) do
      env = Rack::MockRequest.env_for("/health",
                                      "HTTP_HOST" => "evil.example.com",
                                      "REMOTE_ADDR" => "203.0.113.41")
      status, _headers, _body = @rack_app.call(env)
    end
    assert_equal 403, status

    Rubik::Log.stub(:warn, ->(_subsystem, _message) { raise "logger boom" }) do
      session = @session_manager.default_session
      post "/sessions/#{session.id}/cancel", { "_csrf" => "invalid" }, { "HTTP_HOST" => "localhost:4567" }
    end
    assert_equal 403, last_response.status
  end
end
