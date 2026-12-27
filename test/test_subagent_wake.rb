# frozen_string_literal: true

require_relative "test_helper"
require_relative "support/scripted_provider"
require "tmpdir"

# SubagentNoticeRouter behavior: idle notices wake the maestro with an
# autonomous turn (REPL NoticeRouter parity), mid-turn notices enqueue
# into the active loop, and stranded notices land in history.
class TestSubagentWake < Minitest::Test
  def setup
    @tmpdir = Dir.mktmpdir("rubik-web-subagent-wake-test")
    @snapshot_dir = File.join(@tmpdir, ".snapshots")
  end

  def teardown
    @session_manager&.dispose_all!
    FileUtils.rm_rf(@tmpdir)
  end

  def build_session(responses, reactive_wakeup: true)
    @provider = ScriptedProvider.new(responses)
    @session_manager = Rubik::Web::SessionManager.new(
      default_root_dir: @tmpdir,
      provider: @provider,
      model: "scripted-model",
      snapshot_dir: @snapshot_dir
    )
    @session = @session_manager.create(id: "sess_wake")
    @session.config.set("subagents.reactive_wakeup", false) unless reactive_wakeup
    @session
  end

  def wait_for_turn_settle
    wait_until { !@provider.calls.empty? }
    wait_until { !@session.turn_active? }
  end

  def history_text
    @session.conversation_history.map { |row| row[:content] || row["content"] }.join("\n")
  end

  def emit_question(id: "sub-1", question_id: "q-9", reason: "Which env?")
    @session.event_bus.emit(
      :subagent_question,
      { id: id, role: "dev", state: "waiting_input", question_id: question_id, reason: reason, timeout: 30 }
    )
  end

  def test_idle_question_notice_wakes_maestro_once_with_question_context
    build_session(["maestro answered"])

    emit_question
    wait_for_turn_settle

    assert_equal 1, @provider.calls.size
    messages_text = @provider.calls[0][:messages].inspect
    assert_includes messages_text, "q-9"
    assert_includes messages_text, "Which env?"
    assert_includes messages_text, "send_message"

    text = history_text
    assert_includes text, "<subagent_notifications>"
    assert_includes text, "maestro answered"
    refute_includes text, "[reactive subagent wake-up]"
  end

  def test_reactive_wakeup_disabled_injects_history_without_turn
    build_session([], reactive_wakeup: false)

    # EventBus#emit drains subscribers synchronously, so any wake turn would
    # already be active before this call returns.
    emit_question

    assert_empty @provider.calls
    refute @session.turn_active?
    refute @session.subagent_notice_router.pending_wake_notices?
    assert_includes history_text, "<subagent_notifications>"
    assert_includes history_text, "q-9"
  end

  def test_non_wake_notice_injects_without_turn
    build_session(["unused"])

    @session.event_bus.emit(
      :subagent_context_compacted,
      { id: "sub-2", role: "dev", state: "running", reason: "history too long" }
    )

    assert_empty @provider.calls
    refute @session.turn_active?
    refute @session.subagent_notice_router.pending_wake_notices?
    assert_includes history_text, "sub-2"
  end

  def test_mid_turn_notice_enqueues_into_active_loop
    captured = {}
    responder = lambda do |_messages, _opts|
      captured[:loop] = @session.active_loop
      captured[:turn_active] = @session.turn_active?
      captured[:result] = @session.subagent_notice_router.route_notice(
        kind: :question, id: "sub-3", role: "dev", state: "waiting_input",
        question_id: "q-3", reason: "Mid-turn?", timeout: 30
      )
      "done"
    end
    build_session([responder])

    @session.start_turn("hello")
    wait_for_turn_settle

    refute_nil captured[:loop]
    assert captured[:turn_active]
    assert_equal :enqueued, captured[:result]
    assert_includes history_text, "q-3"
  end

  def test_notice_during_autonomous_turn_does_not_chain
    responder = lambda do |_messages, _opts|
      @session.event_bus.emit(
        :subagent_question,
        { id: "sub-2", role: "dev", state: "waiting_input", question_id: "q-2", reason: "Second?", timeout: 30 }
      )
      "first wake done"
    end
    build_session([responder, "second wake should not happen"])

    emit_question(id: "sub-1", question_id: "q-1", reason: "First?")
    wait_for_turn_settle

    assert_equal 1, @provider.calls.size
    refute @session.turn_active?
    refute @session.subagent_notice_router.pending_wake_notices?
    assert_includes history_text, "q-2"
  end

  def test_stranded_notice_delivered_to_history_after_turn
    responder = lambda do |_messages, _opts|
      @session.active_loop.enqueue_subagent_notice(
        kind: :completed, id: "sub-9", role: "dev", state: "completed"
      )
      "done"
    end
    build_session([responder])

    @session.start_turn("hi")
    wait_for_turn_settle

    assert_includes history_text, "sub-9"
  end
end
