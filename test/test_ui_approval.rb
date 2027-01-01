# frozen_string_literal: true

require_relative "test_helper"
require_relative "support/scripted_provider"
require "rubik/repl/confirmations"
require "json"
require "tmpdir"

# UI_APPROVAL coeffect -> ApprovalBroker -> HTTP resolve.
# The session provides the upstream UI-agnostic yes/no approval callback
# (rubik #1253): consumers such as REPL::Confirmations#ask_yes_no delegate
# here instead of a TTY prompt, and the prompt renders as a Permission
# card resolved through the existing approvals endpoints.
class TestUiApproval < Minitest::Test
  include Rack::Test::Methods

  # Minimal shell carrying only what Confirmations#ui_approval_callback
  # reads: a runtime_manager whose context provides UI_APPROVAL.
  class UiApprovalShell
    include Rubik::REPL::Confirmations

    attr_reader :runtime_manager

    def initialize(runtime_manager)
      @runtime_manager = runtime_manager
      @output = StringIO.new
      @input = StringIO.new
    end
  end

  def setup
    @tmpdir = Dir.mktmpdir("rubik-web-ui-approval-test")
    @snapshot_dir = File.join(@tmpdir, ".snapshots")
    @provider = ScriptedProvider.new(["ok"])
    @session_manager = Rubik::Web::SessionManager.new(
      default_root_dir: @tmpdir,
      provider: @provider,
      model: "scripted-model",
      snapshot_dir: @snapshot_dir
    )
    @session = @session_manager.create(id: "sess_ui_approval")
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

  def post_decision(approval_id, decision, token:)
    headers = {
      "HTTP_HOST" => "127.0.0.1",
      "CONTENT_TYPE" => "application/json",
      "HTTP_X_CSRF_TOKEN" => token
    }
    post "/sessions/sess_ui_approval/approvals/#{approval_id}", JSON.generate(decision: decision), headers
  end

  def wait_for_pending(timeout: 2.0)
    wait_until(timeout: timeout, message: "Timed out waiting for pending approval") do
      @session.approval_broker.pending.first
    end
  end

  def test_session_provides_ui_approval_coeffect
    callback = Rubik::Coeffects.get(
      @session.runtime_manager.context, Rubik::Coeffects::UI_APPROVAL
    )

    assert_same @session.ui_approval, callback
    assert_respond_to callback, :call
  end

  def test_ui_approval_approve_round_trips_through_http_and_sse
    token = fetch_csrf_token
    queue = @session.broadcaster.subscribe

    worker = Thread.new { @session.ui_approval.call("Allow unclassified command?", default: "n") }

    pending = wait_for_pending
    assert_equal "approval", pending[:kind]
    assert_equal "Allow unclassified command?", pending[:title]
    assert_equal({ "default" => "n" }, pending[:details])

    post_decision(pending[:id], "approve", token: token)
    assert_equal 200, last_response.status
    assert_equal true, worker.value

    events = []
    events << queue.pop(true) until queue.empty?
    assert_includes events.map { |ev| ev[:event] }, "approval_requested"
    assert_includes events.map { |ev| ev[:event] }, "approval_resolved"
  ensure
    @session.approval_broker.cancel_all!
    join_or_kill(worker)
    @session.broadcaster.unsubscribe(queue) if queue
  end

  def test_ui_approval_deny_returns_false
    token = fetch_csrf_token

    worker = Thread.new { @session.ui_approval.call("Allow unclassified command?", default: "n") }

    pending = wait_for_pending
    post_decision(pending[:id], "deny", token: token)
    assert_equal 200, last_response.status

    assert_equal false, worker.value
  ensure
    @session.approval_broker.cancel_all!
    join_or_kill(worker)
  end

  def test_ui_approval_broker_cancel_returns_nil_for_caller_default
    worker = Thread.new { @session.ui_approval.call("Allow unclassified command?", default: "n") }

    wait_for_pending
    @session.approval_broker.cancel_all!

    assert_nil worker.value
  ensure
    @session.approval_broker.cancel_all!
    join_or_kill(worker)
  end

  def test_ui_approval_session_cancel_when_idle_preserves_background_approval
    token = fetch_csrf_token
    worker = Thread.new { @session.ui_approval.call("Allow unclassified command?", default: "n") }

    pending = wait_for_pending
    assert_equal false, @session.cancel_turn
    pending_ids = @session.approval_broker.pending.map { |entry| entry[:id] }
    assert_equal [pending[:id]], pending_ids

    post_decision(pending[:id], "approve", token: token)
    assert_equal 200, last_response.status
    assert worker.join(3), "UI approval worker never returned after resolve"
    assert_equal true, worker.value
  ensure
    @session.approval_broker.cancel_all!
    join_or_kill(worker)
  end

  def test_confirmations_ask_yes_no_delegates_to_ui_approval_coeffect
    token = fetch_csrf_token
    shell = UiApprovalShell.new(@session.runtime_manager)

    worker = Thread.new { shell.ask_yes_no("Proceed with the plan?", default: "n") }

    pending = wait_for_pending
    assert_equal "approval", pending[:kind]
    assert_equal "Proceed with the plan?", pending[:title]

    post_decision(pending[:id], "approve", token: token)
    assert_equal 200, last_response.status

    assert_equal "y", worker.value
  ensure
    @session.approval_broker.cancel_all!
    join_or_kill(worker)
  end
end
