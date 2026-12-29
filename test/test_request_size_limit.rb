# frozen_string_literal: true

require "json"
require "rack/mock"
require "tmpdir"
require "fileutils"
require_relative "test_helper"
require_relative "support/scripted_provider"

# #48: prompt/goal/approval-answer/history endpoints previously accepted
# >=2MB bodies with no cap. Oversized bodies must now be rejected with
# 413 before routing/CSRF/provider work, at App level and via Server.
class TestRequestSizeLimit < Minitest::Test
  include Rack::Test::Methods

  LIMIT = 4096

  def setup
    @tmpdir = Dir.mktmpdir("rubik-web-size-limit-test")
    @provider = ScriptedProvider.new(["ok"])
    @session_manager = Rubik::Web::SessionManager.new(
      default_root_dir: @tmpdir,
      provider: @provider,
      model: "scripted-model",
      snapshot_dir: File.join(@tmpdir, ".snapshots")
    )
    @session = @session_manager.create(id: "size_session")
    @rack_app = Rubik::Web::App.build(session_manager: @session_manager, max_request_bytes: LIMIT).freeze.app
    @token = fetch_csrf_token
  end

  def teardown
    @session_manager&.dispose_all!
    FileUtils.rm_rf(@tmpdir) if @tmpdir && Dir.exist?(@tmpdir)
  end

  def app
    @rack_app
  end

  def test_build_rejects_invalid_max_request_bytes
    [0, -1, "1024", nil, 1.5].each do |value|
      error = assert_raises(ArgumentError) do
        Rubik::Web::App.build(session_manager: @session_manager, max_request_bytes: value)
      end

      assert_includes error.message, "max_request_bytes"
    end
  end

  def test_oversized_turn_prompt_is_rejected_with_413
    post_json_raw("/sessions/size_session/turns", oversized_json("prompt"))

    assert_equal 413, last_response.status
    assert_includes last_response.content_type, "application/json"
    assert_includes last_response.body, "too large"
    refute_includes last_response.body, "x" * 64
    sleep 0.2
    assert_empty @provider.calls
  end

  def test_oversized_goal_is_rejected_with_413
    post_json_raw("/sessions/size_session/goals", oversized_json("goal"))

    assert_equal 413, last_response.status
    assert_includes last_response.body, "too large"
    sleep 0.2
    assert_empty @provider.calls
  end

  def test_oversized_approval_answer_is_rejected_and_stays_pending
    thread, entry_id = seed_pending_approval
    begin
      post_json_raw("/sessions/size_session/approvals/#{entry_id}", oversized_json("answer"))

      assert_equal 413, last_response.status
      assert_includes @session.approval_broker.pending.map { |item| item[:id].to_s }, entry_id.to_s

      post_json_raw("/sessions/size_session/partials/approvals/#{entry_id}", oversized_form("answer"))
      assert_equal 413, last_response.status

      post_json_raw("/sessions/size_session/approvals/#{entry_id}", JSON.generate(decision: "answer", answer: "one"))
      assert_equal 200, last_response.status
      assert_equal "one", thread.value[:answer]
    ensure
      resolve_pending(entry_id, thread)
    end
  end

  def test_oversized_history_resume_is_rejected_with_413
    post_json_raw("/sessions/size_session/resume", oversized_json("padding"))

    assert_equal 413, last_response.status
    assert_includes last_response.body, "too large"
  end

  def test_oversized_partial_turn_is_rejected_with_413
    post "/sessions/size_session/partials/turns", { "prompt" => "x" * (LIMIT + 1024) }, json_headers

    assert_equal 413, last_response.status
    sleep 0.2
    assert_empty @provider.calls
  end

  def test_body_at_exact_limit_is_accepted_and_one_byte_over_is_rejected
    overhead = JSON.generate(prompt: "").bytesize
    exact_body = JSON.generate(prompt: "x" * (LIMIT - overhead))
    assert_equal LIMIT, exact_body.bytesize

    post_json_raw("/sessions/size_session/turns", JSON.generate(prompt: "x" * (LIMIT - overhead + 1)))
    assert_equal 413, last_response.status

    post_json_raw("/sessions/size_session/turns", exact_body)
    assert_equal 202, last_response.status
    wait_until { @provider.calls.any? }
  end

  def test_body_without_or_lying_content_length_is_capped_by_actual_bytes
    assert_equal 413, raw_post_status(oversized_json("prompt"), content_length: nil)
    assert_equal 413, raw_post_status(oversized_json("prompt"), content_length: "10")
  end

  def test_get_requests_are_not_capped
    env = Rack::MockRequest.env_for("/health", method: "GET", input: "x" * (LIMIT + 1024))
    env["HTTP_HOST"] = "127.0.0.1:4567"
    status, _headers, _body = @rack_app.call(env)

    assert_equal 200, status
  end

  def test_normal_sized_turn_is_unaffected
    post_json_raw("/sessions/size_session/turns", JSON.generate(prompt: "hello"))

    assert_equal 202, last_response.status
    wait_until { @provider.calls.any? }
  end

  private

  def json_headers
    { "HTTP_HOST" => "127.0.0.1", "CONTENT_TYPE" => "application/json", "HTTP_X_CSRF_TOKEN" => @token }
  end

  def post_json_raw(path, body)
    post path, body, json_headers
  end

  def oversized_json(key)
    JSON.generate(key => "x" * (LIMIT + 1024))
  end

  def oversized_form(key)
    { key => "x" * (LIMIT + 1024) }
  end

  def seed_pending_approval
    thread = Thread.new do
      @session.approval_broker.request(kind: "ask_user", title: "Pick one", timeout: 5)
    end
    wait_until { @session.approval_broker.pending.any? }
    [thread, @session.approval_broker.pending.first[:id]]
  end

  def resolve_pending(entry_id, thread)
    return unless thread.alive?

    @session.approval_broker.resolve(entry_id, decision: "deny")
    thread.join(2)
  rescue StandardError
    thread.kill
  end

  # Full-env call: Rack::Test always sends a truthful Content-Length,
  # so exercise the "missing/lying header" paths directly.
  def raw_post_status(body, content_length:)
    env = Rack::MockRequest.env_for("/sessions/size_session/turns", method: "POST", input: body)
    env["HTTP_HOST"] = "127.0.0.1:4567"
    env["CONTENT_TYPE"] = "application/json"
    env["HTTP_X_CSRF_TOKEN"] = @token
    if content_length.nil?
      env.delete("CONTENT_LENGTH")
    else
      env["CONTENT_LENGTH"] = content_length
    end
    status, _headers, response_body = @rack_app.call(env)
    response_body.each { |chunk| chunk } if response_body.respond_to?(:each)
    status
  end
end

class TestRequestSizeLimitServer < Minitest::Test
  def test_server_rejects_invalid_max_request_bytes
    [0, -1, "1024", nil].each do |value|
      error = assert_raises(ArgumentError) do
        Rubik::Web::Server.new(host: "127.0.0.1", port: 4567, max_request_bytes: value)
      end

      assert_includes error.message, "max_request_bytes"
    end
  end

  def test_server_default_cap_matches_documented_limit
    server = Rubik::Web::Server.new(host: "127.0.0.1", port: 4567)

    assert_equal 1_048_576, server.max_request_bytes
    assert_equal Rubik::Web::RequestSizeLimit::DEFAULT_LIMIT, server.max_request_bytes
  ensure
    server&.stop
  end

  def test_server_cap_applies_to_supplied_custom_app
    server = Rubik::Web::Server.new(app: ok_app, max_request_bytes: 1024)
    session = Rack::Test::Session.new(Rack::MockSession.new(server.rack_app))

    session.post "/", "x" * 2048, { "HTTP_HOST" => "127.0.0.1:4567" }
    assert_equal 413, session.last_response.status

    session.post "/", "x" * 16, { "HTTP_HOST" => "127.0.0.1:4567" }
    assert_equal 200, session.last_response.status
  ensure
    server&.stop
  end

  def test_server_cap_covers_authenticated_login_post
    server = Rubik::Web::Server.new(
      app: ok_app, auth_token: "test-token-1234567890", max_request_bytes: 1024
    )
    session = Rack::Test::Session.new(Rack::MockSession.new(server.rack_app))

    session.post "/auth", "x" * 2048, { "HTTP_HOST" => "127.0.0.1:4567" }
    assert_equal 413, session.last_response.status

    session.post "/auth", "token=wrong", { "HTTP_HOST" => "127.0.0.1:4567" }
    assert_equal 401, session.last_response.status
  ensure
    server&.stop
  end

  private

  def ok_app
    ->(_env) { [200, { "content-type" => "text/plain" }, ["ok"]] }
  end
end
