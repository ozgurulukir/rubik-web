# frozen_string_literal: true

require_relative "test_helper"
require_relative "support/scripted_provider"
require "tmpdir"

# SubagentNoticeRouter behavior: idle notices wake the maestro with an
# autonomous turn (REPL NoticeRouter parity), mid-turn notices enqueue
# into the active loop, and stranded notices land in history.
class TestSubagentWake < Minitest::Test
  CANARY = "sk-ant-secretvalue1234567890"
  MASK = Rubik::Redactor::MASK_STRING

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

  def test_notice_reason_redacted_before_history_and_llm_context
    build_session(["maestro answered"])

    emit_question(reason: "Need Bearer #{CANARY} to continue")
    wait_for_turn_settle

    assert_equal 1, @provider.calls.size
    text = history_text
    refute_includes text, CANARY
    assert_includes text, MASK
    refute_includes @provider.calls[0][:messages].inspect, CANARY
    assert_includes @provider.calls[0][:messages].inspect, MASK
  end

  def test_parent_message_and_unit_event_reasons_redacted_in_history
    build_session([], reactive_wakeup: false)

    @session.event_bus.emit(
      Rubik::Events::SUBAGENT_MESSAGE_TO_PARENT,
      { sender_id: "sub-msg", message: "api_key=#{CANARY}" }
    )
    @session.event_bus.emit(
      Rubik::Events::UNIT_STATE_CHANGED,
      { type: :task, unit_id: "unit-1", to_state: :failed, reason: "Bearer #{CANARY}" }
    )

    text = history_text
    refute_includes text, CANARY
    assert_equal 2, text.scan(MASK).size
    assert_includes text, "sub-msg"
    assert_includes text, "unit-1"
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

  def test_lifecycle_events_do_not_inject_history_or_wake_maestro
    build_session(["unused"])

    @session.event_bus.emit(
      Rubik::Events::SUBAGENT_STARTED,
      { id: "sub-life", parent_id: "root", role: "reviewer", type: "review", state: :pending, max_steps: 5 }
    )
    @session.event_bus.emit(
      Rubik::Events::SUBAGENT_STATE_CHANGED,
      { id: "sub-life", parent_id: "root", role: "reviewer", type: "review",
        state: :running, from_state: :pending, to_state: :running, max_steps: 5 }
    )

    assert_empty @provider.calls
    refute @session.turn_active?
    refute @session.subagent_notice_router.pending_wake_notices?
    refute_includes history_text, "sub-life"
    assert_equal 2, @session.subagent_tracker.snapshot.size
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

  def test_route_notice_falls_through_after_teardown_clear_and_drain
    build_session(["unused"])
    fake_loop = build_fake_loop

    @session.send(:acquire_turn_slot!)
    @session.send(:activate_active_loop!, fake_loop)
    assert_equal :enqueued, @session.subagent_notice_router.route_notice(notice_for("sub-before"))

    stranded = @session.send(:finish_active_loop_and_drain, fake_loop, nil)
    @session.subagent_notice_router.deliver_notices(stranded, arm_wake: false)
    assert_equal :injected, @session.subagent_notice_router.route_notice(notice_for("sub-after"))

    assert_empty fake_loop.subagent_notice_inbox.drain_all
    assert_includes history_text, "sub-before"
    assert_includes history_text, "sub-after"
  ensure
    @session&.send(:release_turn_slot!)
  end

  def test_concurrent_route_notice_and_teardown_drain_never_strands_notices
    build_session([], reactive_wakeup: false)
    iterations = 150
    dead_loops = []
    mutex = Mutex.new

    emitter = Thread.new do
      iterations.times do |i|
        @session.subagent_notice_router.route_notice(notice_for("sub-race-#{i}"))
      end
    end

    loop_thread = Thread.new do
      iterations.times do
        fake_loop = build_fake_loop
        mutex.synchronize { dead_loops << fake_loop }
        @session.send(:acquire_turn_slot!)
        @session.send(:activate_active_loop!, fake_loop)
        Thread.pass
        stranded = @session.send(:finish_active_loop_and_drain, fake_loop, nil)
        @session.subagent_notice_router.deliver_notices(stranded, arm_wake: false)
        @session.send(:release_turn_slot!)
      end
    end

    emitter.join
    loop_thread.join

    leaked = dead_loops.flat_map { |l| l.subagent_notice_inbox.drain_all }
    assert_empty leaked
    text = history_text
    iterations.times { |i| assert_includes text, "sub-race-#{i}" }
  end

  def test_notice_in_pre_loop_snapshot_window_reaches_step_one_and_history
    build_session(["saw pre-loop notice"])
    orig_register = @session.method(:register_turn_cancel_token)
    @session.define_singleton_method(:register_turn_cancel_token) do
      token = orig_register.call
      subagent_notice_router.route_notice(kind: :completed, id: "sub-pre", role: "dev", state: "completed")
      token
    end

    @session.run_turn("hello")

    assert_equal 1, @provider.calls.size
    assert_includes @provider.calls[0][:messages].inspect, "sub-pre"
    assert_includes history_text, 'id="sub-pre"'
    assert_equal 1, history_text.scan('id="sub-pre"').size
    refute @session.subagent_notice_router.pending_wake_notices?
  end

  def test_notice_during_reset_for_new_run_reaches_step_one
    build_session(["done"])
    orig_build = @session.method(:build_loop_runner)
    session = @session
    @session.define_singleton_method(:build_loop_runner) do |*args, **kwargs|
      runner = orig_build.call(*args, **kwargs)
      inbox = runner.subagent_notice_inbox
      orig_reset = inbox.method(:reset_for_new_run!)
      inbox.define_singleton_method(:reset_for_new_run!) do
        session.subagent_notice_router.route_notice(
          kind: :completed, id: "sub-reset", role: "dev", state: "completed"
        )
        orig_reset.call
      end
      runner
    end

    @session.start_turn("hello")
    wait_for_turn_settle

    assert_equal 1, @provider.calls.size
    assert_includes @provider.calls[0][:messages].inspect, "sub-reset"
  end

  def test_notice_during_render_system_prompt_reaches_step_one_on_single_step_turn
    build_session(["saw prompt-window notice"])
    orig_build = @session.method(:build_loop_runner)
    session = @session
    @session.define_singleton_method(:build_loop_runner) do |*args, **kwargs|
      runner = orig_build.call(*args, **kwargs)
      orig_render = runner.method(:render_system_prompt)
      runner.define_singleton_method(:render_system_prompt) do |**render_kwargs|
        session.subagent_notice_router.route_notice(
          kind: :completed, id: "sub-render", role: "dev", state: "completed"
        )
        orig_render.call(**render_kwargs)
      end
      runner
    end

    @session.run_turn("hello")

    assert_equal 1, @provider.calls.size
    assert_includes @provider.calls[0][:messages].inspect, "sub-render"
    refute @session.subagent_notice_router.pending_wake_notices?
  end

  def test_autonomous_turn_pre_loop_and_reset_notices_do_not_chain
    build_session(["first wake", "should not chain"])
    orig_build = @session.method(:build_loop_runner)
    session = @session
    @session.define_singleton_method(:build_loop_runner) do |*args, **kwargs|
      session.subagent_notice_router.route_notice(
        kind: :question, id: "sub-auto-pre", role: "dev", state: "waiting_input",
        question_id: "q-auto-pre", reason: "Pre-loop?", timeout: 30
      )
      runner = orig_build.call(*args, **kwargs)
      inbox = runner.subagent_notice_inbox
      orig_reset = inbox.method(:reset_for_new_run!)
      inbox.define_singleton_method(:reset_for_new_run!) do
        session.subagent_notice_router.route_notice(
          kind: :question, id: "sub-auto-reset", role: "dev", state: "waiting_input",
          question_id: "q-auto-reset", reason: "During reset?", timeout: 30
        )
        orig_reset.call
      end
      runner
    end

    emit_question(id: "sub-1", question_id: "q-1", reason: "First?")
    wait_for_turn_settle

    assert_equal 1, @provider.calls.size
    step_one_messages = @provider.calls[0][:messages].inspect
    assert_includes step_one_messages, "q-auto-pre"
    assert_includes step_one_messages, "q-auto-reset"
    assert_includes history_text, "q-auto-pre"
    refute @session.subagent_notice_router.pending_wake_notices?
  end

  def test_early_setup_failure_flushes_pre_loop_notices
    build_session([], reactive_wakeup: false)
    @session.define_singleton_method(:build_loop_runner) do |*_args, **_kwargs|
      subagent_notice_router.route_notice(kind: :completed, id: "sub-fail", role: "dev", state: "completed")
      raise "boom before loop"
    end

    assert_raises(RuntimeError) { @session.run_turn("hello") }

    assert_includes history_text, "sub-fail"
  end

  def test_loop_error_before_on_run_ready_flushes_pre_loop_notices
    build_session([], reactive_wakeup: false)
    orig_build = @session.method(:build_loop_runner)
    session = @session
    @session.define_singleton_method(:build_loop_runner) do |*args, **kwargs|
      runner = orig_build.call(*args, **kwargs)
      runner.define_singleton_method(:render_system_prompt) do |**_render_kwargs|
        session.subagent_notice_router.route_notice(
          kind: :completed, id: "sub-pre-ready-err", role: "dev", state: "completed"
        )
        raise "boom before on_run_ready"
      end
      runner
    end

    assert_raises(RuntimeError) { @session.run_turn("hello") }

    assert_nil @session.active_loop
    assert_includes history_text, "sub-pre-ready-err"
    refute @session.subagent_notice_router.pending_wake_notices?
  end

  def test_goal_loop_pre_loop_and_reset_notices_reach_step_one
    build_session(["goal done"])
    orig_build = @session.method(:build_loop_runner)
    session = @session
    @session.define_singleton_method(:build_loop_runner) do |*args, **kwargs|
      session.subagent_notice_router.route_notice(kind: :completed, id: "sub-goal", role: "dev", state: "completed")
      runner = orig_build.call(*args, **kwargs)
      inbox = runner.subagent_notice_inbox
      orig_reset = inbox.method(:reset_for_new_run!)
      inbox.define_singleton_method(:reset_for_new_run!) do
        session.subagent_notice_router.route_notice(
          kind: :completed, id: "sub-goal-reset", role: "dev", state: "completed"
        )
        orig_reset.call
      end
      runner
    end

    @session.set_auto_apply_mode!("on_test")
    @session.start_goal("ship it", steps: 5)
    wait_for_turn_settle

    assert_equal 1, @provider.calls.size
    step_one_messages = @provider.calls[0][:messages].inspect
    assert_includes step_one_messages, "sub-goal"
    assert_includes step_one_messages, "sub-goal-reset"
    assert_includes history_text, "sub-goal"
  end

  def test_on_run_ready_activates_loop_once_without_stale_callback
    build_session(["unused"])
    refute @session.respond_to?(:once_activate_loop_callback, true)

    fake_loop = build_fake_loop
    @session.send(:acquire_turn_slot!)
    @session.send(:begin_pre_loop_notice_capture!)
    assert_equal :enqueued, @session.subagent_notice_router.route_notice(notice_for("sub-once"))

    @session.send(:activate_active_loop!, fake_loop)
    @session.send(:activate_active_loop!, fake_loop)

    assert_equal 1, fake_loop.subagent_notice_inbox.drain_all.size
    assert_equal fake_loop, @session.active_loop
  ensure
    @session&.send(:finish_active_loop_and_drain, fake_loop, nil) if defined?(fake_loop) && fake_loop
    @session&.send(:release_turn_slot!)
  end

  def test_deliver_notices_rescues_per_notice
    build_session([], reactive_wakeup: false)
    calls = 0
    orig_inject = @session.method(:inject_notice_into_history)
    @session.define_singleton_method(:inject_notice_into_history) do |notice|
      calls += 1
      raise "bad notice" if notice[:id] == "sub-bad"

      orig_inject.call(notice)
    end

    @session.subagent_notice_router.deliver_notices(
      [notice_for("sub-bad"), notice_for("sub-good")], arm_wake: false
    )

    assert_equal 2, calls
    assert_includes history_text, "sub-good"
  end

  def test_merge_pre_loop_notices_falls_back_per_notice_when_batch_format_fails
    build_session([], reactive_wakeup: false)
    snapshot = @session.send(:begin_pre_loop_notice_capture!)
    @session.subagent_notice_router.route_notice(notice_for("sub-good"))
    @session.subagent_notice_router.route_notice(notice_for("sub-bad"))

    orig_block = Rubik::SubagentContract::Notices.method(:history_block)
    Rubik::SubagentContract::Notices.define_singleton_method(:history_block) do |notices|
      raise "malformed notice" if notices.any? { |n| n[:id] == "sub-bad" }

      orig_block.call(notices)
    end

    @session.send(:merge_pre_loop_notices_into!, snapshot)

    assert_includes history_text, "sub-good"
  ensure
    if defined?(orig_block) && orig_block
      Rubik::SubagentContract::Notices.define_singleton_method(:history_block, orig_block)
    end
  end

  private

  def notice_for(id)
    { kind: :completed, id: id, role: "dev", state: "completed" }
  end

  def build_fake_loop
    inbox = Rubik::Orchestrator::SubagentNoticeInbox.new
    Struct.new(:subagent_notice_inbox) do
      def enqueue_subagent_notice(notice)
        subagent_notice_inbox.enqueue(notice)
      end
    end.new(inbox)
  end
end
