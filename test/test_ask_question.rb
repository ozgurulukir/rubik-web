# frozen_string_literal: true

require_relative "test_helper"
require_relative "support/scripted_provider"
require "json"
require "tmpdir"

# ask_question tool -> WebDialog coeffect -> ApprovalBroker -> HTTP resolve.
# Regression coverage for the tool failing closed with "no UI dialog is
# available in this runtime context" because the session never provided
# the ui_dialog coeffect.
class TestAskQuestion < Minitest::Test
  include Rack::Test::Methods

  def setup
    @tmpdir = Dir.mktmpdir("rubik-web-ask-question-test")
    @snapshot_dir = File.join(@tmpdir, ".snapshots")
    @provider = ScriptedProvider.new(["ok"])
    @session_manager = Rubik::Web::SessionManager.new(
      default_root_dir: @tmpdir,
      provider: @provider,
      model: "scripted-model",
      snapshot_dir: @snapshot_dir
    )
    @session = @session_manager.create(id: "sess_ask")
    @rack_app = Rubik::Web::App.build(
      session_manager: @session_manager,
      sse_keepalive_interval: 0.1
    ).freeze.app
    @tool = @session.tool_registry.get("ask_question")
  end

  def teardown
    @session_manager.dispose_all!
    FileUtils.rm_rf(@tmpdir)
  end

  def app
    @rack_app
  end

  def post_answer(approval_id, payload, token:)
    headers = {
      "HTTP_HOST" => "127.0.0.1",
      "CONTENT_TYPE" => "application/json",
      "HTTP_X_CSRF_TOKEN" => token
    }
    post "/sessions/sess_ask/approvals/#{approval_id}", JSON.generate(payload), headers
  end

  def wait_for_pending(timeout: 2.0)
    wait_until(timeout: timeout, message: "Timed out waiting for pending question") do
      @session.approval_broker.pending.first
    end
  end

  def test_session_provides_ui_dialog_coeffect
    dialog = Rubik::Coeffects.get(
      @session.runtime_manager.context, Rubik::Coeffects::UI_DIALOG
    )

    assert_same @session.ui_dialog, dialog
    assert_predicate dialog, :interactive?
  end

  def test_ask_question_single_choice_round_trips_through_http
    token = fetch_csrf_token
    queue = @session.broadcaster.subscribe

    worker = Thread.new do
      @tool.execute(
        "questions" => [
          { "question" => "Which database?", "options" => ["SQLite", "Postgres"] }
        ]
      )
    end

    pending = wait_for_pending
    assert_equal "ask_user", pending[:kind]
    assert_equal "Which database?", pending[:title]
    assert_equal ["SQLite", "Postgres"], pending[:options]

    post_answer(pending[:id], { decision: "answer", answer: "Postgres" }, token: token)
    assert_equal 200, last_response.status

    result = worker.value
    refute result.error?
    assert_equal "Question: \"Which database?\"\nUser response: Postgres", result.to_s

    events = []
    events << queue.pop(true) until queue.empty?
    assert_includes events.map { |ev| ev[:event] }, "approval_requested"
    assert_includes events.map { |ev| ev[:event] }, "approval_resolved"
  ensure
    @session.approval_broker.cancel_all!
    join_or_kill(worker)
    @session.broadcaster.unsubscribe(queue) if queue
  end

  def test_ask_question_multi_select_round_trips_through_http
    token = fetch_csrf_token

    worker = Thread.new do
      @tool.execute(
        "questions" => [
          {
            "question" => "Which components to test?",
            "options" => ["Unit", "Integration", "E2E"],
            "is_multi_select" => true
          }
        ]
      )
    end

    pending = wait_for_pending
    assert_equal({ "multi_select" => true }, pending[:details])

    post_answer(
      pending[:id],
      { decision: "answer", answer: JSON.generate(["Unit", "E2E"]) },
      token: token
    )
    assert_equal 200, last_response.status

    result = worker.value
    refute result.error?
    assert_includes result.to_s, '"Unit"'
    assert_includes result.to_s, '"E2E"'
  ensure
    @session.approval_broker.cancel_all!
    join_or_kill(worker)
  end

  def test_ask_question_deny_surfaces_as_cancelled_not_error
    token = fetch_csrf_token

    worker = Thread.new do
      @tool.execute(
        "questions" => [
          { "question" => "Proceed?", "options" => ["Yes", "No"] }
        ]
      )
    end

    pending = wait_for_pending
    post_answer(pending[:id], { decision: "deny" }, token: token)
    assert_equal 200, last_response.status

    result = worker.value
    refute result.error?
    assert_includes result.to_s, "User cancelled question prompt"
  ensure
    @session.approval_broker.cancel_all!
    join_or_kill(worker)
  end

  def test_web_dialog_timeout_and_cancel_return_cancelled
    dialog = Rubik::Web::WebDialog.new(broker: @session.approval_broker, timeout: 0.05)

    assert_equal :cancelled, dialog.ask_single("Timed out?", ["A", "B"])
    assert_equal :cancelled, dialog.ask_multi("Timed out?", ["A", "B"])
    assert_empty @session.approval_broker.pending
  end

  def test_ask_question_batch_asks_sequentially
    token = fetch_csrf_token

    worker = Thread.new do
      @tool.execute(
        "questions" => [
          { "question" => "First?", "options" => ["A1", "A2"] },
          { "question" => "Second?", "options" => ["B1", "B2"] }
        ]
      )
    end

    first = wait_for_pending
    assert_equal "First?", first[:title]
    post_answer(first[:id], { decision: "answer", answer: "A2" }, token: token)
    assert_equal 200, last_response.status

    second = wait_for_pending
    assert_equal "Second?", second[:title]
    post_answer(second[:id], { decision: "answer", answer: "B1" }, token: token)
    assert_equal 200, last_response.status

    result = worker.value
    refute result.error?
    assert_includes result.to_s, "User response: A2"
    assert_includes result.to_s, "User response: B1"
  ensure
    @session.approval_broker.cancel_all!
    join_or_kill(worker)
  end

  def test_web_dialog_broker_cancel_returns_cancelled
    dialog = @session.ui_dialog
    worker = Thread.new { dialog.ask_single("Cancelled?", ["A", "B"]) }

    wait_for_pending
    @session.approval_broker.cancel_all!

    assert_equal :cancelled, worker.value
  ensure
    @session.approval_broker.cancel_all!
    join_or_kill(worker)
  end

  def test_web_dialog_rejects_non_positive_timeout
    assert_raises(ArgumentError) do
      Rubik::Web::WebDialog.new(broker: @session.approval_broker, timeout: 0)
    end
  end

  def test_web_dialog_not_interactive_after_session_dispose
    @session.dispose!

    refute_predicate @session.ui_dialog, :interactive?
  end

  def test_ask_question_free_text_answer_round_trips
    token = fetch_csrf_token

    worker = Thread.new do
      @tool.execute(
        "questions" => [
          { "question" => "Which database?", "options" => ["SQLite", "Postgres"] }
        ]
      )
    end

    pending = wait_for_pending
    post_answer(pending[:id], { decision: "answer", answer: "MariaDB" }, token: token)
    assert_equal 200, last_response.status

    result = worker.value
    refute result.error?
    assert_includes result.to_s, "User response: MariaDB"
  ensure
    @session.approval_broker.cancel_all!
    join_or_kill(worker)
  end
end
