# frozen_string_literal: true

require_relative "test_helper"
require_relative "support/scripted_provider"
require "json"
require "tmpdir"

class TestApprovals < Minitest::Test
  include Rack::Test::Methods

  def setup
    @tmpdir = Dir.mktmpdir("rubik-web-approvals-test")
    @snapshot_dir = File.join(@tmpdir, ".snapshots")
    @provider = ScriptedProvider.new(["ok"])
    @session_manager = Rubik::Web::SessionManager.new(
      default_root_dir: @tmpdir,
      provider: @provider,
      model: "scripted-model",
      snapshot_dir: @snapshot_dir
    )
    @session = @session_manager.create(id: "sess_approval")
    @rack_app = Rubik::Web::App.build(
      session_manager: @session_manager,
      sse_keepalive_interval: 0.1
    ).freeze.app
  end

  def teardown
    @session_manager.dispose_all!
    FileUtils.rm_rf(@tmpdir)
  end

  def app
    @rack_app
  end

  def post_approval(session_id, approval_id, payload, token:)
    headers = {
      "HTTP_HOST" => "127.0.0.1",
      "CONTENT_TYPE" => "application/json"
    }
    headers["HTTP_X_CSRF_TOKEN"] = token if token

    post "/sessions/#{session_id}/approvals/#{approval_id}", JSON.generate(payload), headers
  end

  def wait_for_pending_approval(session, timeout: 2.0)
    wait_until(timeout: timeout, message: "Timed out waiting for pending approval") do
      session.approval_broker.pending.first
    end
  end

  def test_approve_end_to_end_flow
    token = fetch_csrf_token
    queue = @session.broadcaster.subscribe

    worker = Thread.new do
      @session.request_approval(
        kind: "shell_command",
        title: "Run bundle exec rake test?",
        details: { command: "bundle exec rake test" },
        timeout: 5
      )
    end

    pending = wait_for_pending_approval(@session)
    assert_equal "shell_command", pending[:kind]
    assert_equal "Run bundle exec rake test?", pending[:title]

    get "/sessions/sess_approval/approvals", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 200, last_response.status
    list_body = JSON.parse(last_response.body)
    assert_equal 1, list_body["approvals"].size
    assert_equal pending[:id], list_body["approvals"].first["id"]

    post_approval("sess_approval", pending[:id], { decision: "approve" }, token: token)
    assert_equal 200, last_response.status
    body = JSON.parse(last_response.body)
    assert_equal "approve", body["approval"]["decision"]

    result = worker.value
    assert_equal "approve", result[:decision]
    assert_equal pending[:id], result[:id]

    events = []
    events << queue.pop(true) until queue.empty?
    assert_includes events.map { |ev| ev[:event] }, "approval_requested"
    assert_includes events.map { |ev| ev[:event] }, "approval_resolved"
  ensure
    @session.approval_broker.cancel_all!
    join_or_kill(worker)
    @session.broadcaster.unsubscribe(queue) if queue
  end

  def test_deny_and_answer_end_to_end_flows
    token = fetch_csrf_token

    deny_worker = Thread.new do
      @session.request_approval(kind: "file_write", title: "Write config?", timeout: 5)
    end
    deny_pending = wait_for_pending_approval(@session)
    post_approval("sess_approval", deny_pending[:id], { decision: "deny" }, token: token)
    assert_equal 200, last_response.status
    assert_equal "deny", deny_worker.value[:decision]

    ask_worker = Thread.new do
      @session.request_approval(
        kind: "ask_user",
        title: "Which database?",
        options: ["SQLite", "Postgres"],
        timeout: 5
      )
    end
    ask_pending = wait_for_pending_approval(@session)
    post_approval("sess_approval", ask_pending[:id], { decision: "answer", answer: "Postgres" }, token: token)
    assert_equal 200, last_response.status

    ask_result = ask_worker.value
    assert_equal "answer", ask_result[:decision]
    assert_equal "Postgres", ask_result[:answer]
  ensure
    @session.approval_broker.cancel_all!
    join_or_kill(deny_worker)
    join_or_kill(ask_worker)
  end

  def test_approval_timeout_raises_timeout_error
    assert_raises(Rubik::Web::ApprovalBroker::TimeoutError) do
      @session.request_approval(kind: "shell_command", title: "Will timeout", timeout: 0.05)
    end
    assert_empty @session.approval_broker.pending
  end

  def test_double_response_returns_409_conflict
    token = fetch_csrf_token
    worker = Thread.new do
      @session.request_approval(kind: "shell_command", title: "Approve once", timeout: 5)
    end
    pending = wait_for_pending_approval(@session)

    post_approval("sess_approval", pending[:id], { decision: "approve" }, token: token)
    assert_equal 200, last_response.status
    worker.join(2)

    post_approval("sess_approval", pending[:id], { decision: "deny" }, token: token)
    assert_equal 409, last_response.status
  ensure
    @session.approval_broker.cancel_all!
    join_or_kill(worker)
  end

  def test_invalid_decision_returns_400
    token = fetch_csrf_token
    worker = Thread.new do
      @session.request_approval(kind: "shell_command", title: "Bad decision", timeout: 5)
    rescue Rubik::Web::ApprovalBroker::CancelledError
      nil
    end
    pending = wait_for_pending_approval(@session)

    post_approval("sess_approval", pending[:id], { decision: "maybe" }, token: token)
    assert_equal 400, last_response.status
  ensure
    @session.approval_broker.cancel_all!
    join_or_kill(worker)
  end

  def test_unknown_approval_id_returns_404
    token = fetch_csrf_token
    post_approval("sess_approval", "nonexistent", { decision: "approve" }, token: token)
    assert_equal 404, last_response.status
  end

  def test_unknown_session_id_returns_404
    token = fetch_csrf_token
    post_approval("unknown_session", "any_id", { decision: "approve" }, token: token)
    assert_equal 404, last_response.status
  end

  def test_missing_csrf_returns_403
    post_approval("sess_approval", "any_id", { decision: "approve" }, token: nil)
    assert_equal 403, last_response.status
  end

  def test_session_dispose_cancels_pending_approval_cleanly
    error = nil
    worker = Thread.new do
      @session.request_approval(kind: "ask_user", title: "Disposed while waiting", timeout: 10)
    rescue Rubik::Web::ApprovalBroker::CancelledError => e
      error = e
    end

    wait_for_pending_approval(@session)
    @session.dispose!

    assert worker.join(2), "Worker thread did not exit promptly after session.dispose!"
    assert_instance_of Rubik::Web::ApprovalBroker::CancelledError, error
  ensure
    @session.approval_broker.cancel_all!
    join_or_kill(worker)
  end

  def test_blank_answer_for_answer_decision_returns_400
    token = fetch_csrf_token
    worker = Thread.new do
      @session.request_approval(kind: "ask_user", title: "Pick one", timeout: 5)
    rescue Rubik::Web::ApprovalBroker::CancelledError
      nil
    end
    pending = wait_for_pending_approval(@session)

    post_approval("sess_approval", pending[:id], { decision: "answer", answer: "   " }, token: token)
    assert_equal 400, last_response.status
    assert_includes JSON.parse(last_response.body)["error"], "answer"
  ensure
    @session.approval_broker.cancel_all!
    join_or_kill(worker)
  end

  def test_get_approvals_returns_sanitized_pending_summary_consistent_with_sse
    secret = "sk-ant-secretvalue1234567890"
    queue = @session.broadcaster.subscribe
    worker = Thread.new do
      @session.request_approval(
        kind: "shell_command",
        title: "<script>alert(1)</script> Deploy with Authorization: Bearer #{secret}",
        details: {
          "command" => "run deploy",
          "apiKey" => secret,
          "nested" => { "password" => secret, "label" => "visible" }
        },
        options: ["approve #{secret}", "deny"],
        timeout: 5
      )
    rescue Rubik::Web::ApprovalBroker::CancelledError
      nil
    end

    pending = wait_for_pending_approval(@session)
    # Broker summary is the single wire-facing source: already sanitized.
    refute_includes pending[:title].to_s, secret
    assert_includes pending[:title].to_s, Rubik::Redactor::MASK_STRING
    refute_includes JSON.generate(pending), secret
    refute pending[:details].key?("apiKey")
    refute pending[:details]["nested"].key?("password")
    assert_equal "visible", pending[:details]["nested"]["label"]
    refute_includes pending[:options].join(" "), secret

    get "/sessions/sess_approval/approvals", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 200, last_response.status
    refute_includes last_response.body, secret
    refute_includes last_response.body, "apiKey"
    refute_includes last_response.body, "password"

    rest = JSON.parse(last_response.body)["approvals"].first
    refute_nil rest
    assert_equal pending[:id], rest["id"]
    assert_equal pending[:title], rest["title"]
    assert_equal({ "command" => "run deploy", "nested" => { "label" => "visible" } }, rest["details"])
    assert_equal pending[:options], rest["options"]

    events = []
    events << queue.pop(true) until queue.empty?
    requested = events.find { |ev| ev[:event] == "approval_requested" }
    refute_nil requested
    sse_data = requested[:data]
    refute_includes JSON.generate(sse_data), secret
    # REST and SSE representations are consistent.
    assert_equal rest["id"], sse_data["id"] || sse_data[:id]
    assert_equal rest["title"], sse_data["title"] || sse_data[:title]
    assert_equal rest["details"], sse_data["details"] || sse_data[:details]
  ensure
    @session.approval_broker.cancel_all!
    join_or_kill(worker)
    @session.broadcaster.unsubscribe(queue) if queue
  end

  def test_broker_dispose_cancels_pending_and_rejects_new_requests
    broker = Rubik::Web::ApprovalBroker.new
    error = nil
    worker = Thread.new do
      broker.request(kind: "shell_command", title: "Pending before dispose", timeout: 10)
    rescue Rubik::Web::ApprovalBroker::CancelledError => e
      error = e
    end

    wait_until(timeout: 2.0, message: "Timed out waiting for broker pending approval") { broker.pending.size == 1 }
    assert_equal 1, broker.dispose!
    assert broker.disposed?
    assert worker.join(2), "Worker thread did not exit after broker.dispose!"
    assert_instance_of Rubik::Web::ApprovalBroker::CancelledError, error

    assert_raises(Rubik::Web::ApprovalBroker::CancelledError) do
      broker.request(kind: "shell_command", title: "After dispose", timeout: 5)
    end
  ensure
    broker&.dispose!
    join_or_kill(worker)
  end

  def test_non_positive_timeout_raises_argument_error
    broker = Rubik::Web::ApprovalBroker.new
    assert_raises(ArgumentError) do
      broker.request(kind: "shell_command", title: "Bad timeout", timeout: 0)
    end
  end
end
