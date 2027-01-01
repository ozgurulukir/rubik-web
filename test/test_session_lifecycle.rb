# frozen_string_literal: true

require "tmpdir"
require "fileutils"
require "minitest/mock"
require_relative "test_helper"
require_relative "support/scripted_provider"

# Lifecycle and concurrency regressions for Session disposal, turn slots,
# cancellation races, worker registration, and autonomous wake retries.
class TestSessionLifecycle < Minitest::Test
  def setup
    @workspace_dir = Dir.mktmpdir("rubik-web-lifecycle-ws-")
    @snapshot_dir = Dir.mktmpdir("rubik-web-lifecycle-snap-")
  end

  def teardown
    FileUtils.rm_rf(@workspace_dir) if @workspace_dir && Dir.exist?(@workspace_dir)
    FileUtils.rm_rf(@snapshot_dir) if @snapshot_dir && Dir.exist?(@snapshot_dir)
  end

  def build_session(provider)
    Rubik::Web::Session.new(
      root_dir: @workspace_dir,
      provider: provider,
      snapshot_dir: @snapshot_dir
    )
  end

  def test_dispose_waits_for_slow_worker_before_disposing_runtime_and_broker
    session = nil
    runtime_disposed_during_worker = nil
    provider = ScriptedProvider.new([
                                      lambda do |_messages, _opts|
                                        sleep 1.6
                                        runtime_disposed_during_worker = session.runtime_manager.disposed?
                                        "Slow done"
                                      end
                                    ])
    session = build_session(provider)

    worker = session.start_turn("long task")
    sleep 0.05
    assert_predicate worker, :alive?

    session.dispose!

    refute runtime_disposed_during_worker, "Runtime was disposed while the turn worker was still running"
    refute_predicate worker, :alive?
    assert_predicate session.runtime_manager, :disposed?
    assert_predicate session.approval_broker, :disposed?
    assert_raises(Rubik::Web::ApprovalBroker::CancelledError) do
      session.approval_broker.request(kind: "approval", title: "too late")
    end
    refute_includes session.conversation_history.map { |row| row[:content] }, "Slow done"
  ensure
    session&.dispose!
  end

  def test_dispose_warns_and_proceeds_when_worker_outlives_timeout
    entered = Queue.new
    release = Queue.new
    captured = []
    provider = ScriptedProvider.new([lambda { |_messages, _opts|
                                       entered << true
                                       release.pop
                                       "never recorded"
                                     }])
    session = build_session(provider)

    worker = session.start_turn("long task")
    assert_equal true, entered.pop(timeout: 2)
    assert_predicate worker, :alive?

    stub_const_value(Rubik::Web::Session, :DISPOSE_WORKER_TIMEOUT, 0.3) do
      Rubik::Log.stub(:warn, ->(_subsystem, message) { captured << message }) do
        session.dispose!
      end
    end

    # Warn-and-proceed (existing behavior): runtime torn down even though
    # the worker is still alive and blocked in the provider. The timeout
    # note is now a structured #65 audit entry (plus the active-turn
    # disposal anomaly entry emitted by the same dispose! call).
    assert_predicate worker, :alive?
    assert_predicate session.runtime_manager, :disposed?
    timeout_warns = captured.select { |message| message.include?("event=session_disposal_timeout") }
    assert_equal 1, timeout_warns.size
    assert_includes timeout_warns[0], "[AuditLog]"
    assert_includes timeout_warns[0], "result=anomaly"
    assert_includes timeout_warns[0], "session=#{session.id}"
    assert_includes timeout_warns[0], "timeout_seconds=0.3"
  ensure
    release << true
    worker&.join(5)
    session&.dispose!
  end

  def test_dispose_called_from_worker_thread_does_not_deadlock
    session = nil
    provider = ScriptedProvider.new([lambda { |_messages, _opts|
                                       session.dispose!
                                       "done"
                                     }])
    session = build_session(provider)

    worker = session.start_turn("self dispose")
    assert worker.join(5), "dispose! from the worker thread deadlocked"
    assert_predicate session, :disposed?
  ensure
    session&.dispose!
  end

  def test_start_turn_releases_turn_slot_when_thread_creation_fails
    provider = ScriptedProvider.new(["recovered"])
    session = build_session(provider)

    Thread.stub(:new, ->(*) { raise ThreadError, "simulated thread creation failure" }) do
      assert_raises(ThreadError) { session.start_turn("boom") }
    end

    refute_predicate session, :turn_active?
    worker = session.start_turn("next turn")
    assert worker.join(5)
    refute_predicate session, :turn_active?
    replies = session.conversation_history.filter_map { |row| row[:content] if row[:role] == "assistant" }
    assert_equal ["recovered"], replies
  ensure
    session&.dispose!
  end

  def test_cancel_landing_after_loop_finishes_does_not_record_assistant_reply
    provider = ScriptedProvider.new(["Should not be recorded"])
    session = build_session(provider)
    session.define_singleton_method(:record_assistant_reply!) do |result|
      cancel_turn
      super(result)
    end

    worker = session.start_turn("hello")
    assert worker.join(5)
    refute_predicate session, :turn_active?
    assert_equal [{ role: "user", content: "hello" }], session.conversation_history
  ensure
    session&.dispose!
  end

  def test_cancel_turn_cancels_token_under_state_mutex
    entered = Queue.new
    release = Queue.new
    provider = ScriptedProvider.new([
                                      lambda do |_messages, _opts|
                                        entered << true
                                        release.pop
                                        "done"
                                      end
                                    ])
    session = build_session(provider)
    state_mutex = session.instance_variable_get(:@state_mutex)
    token_cancelled_under_lock = nil

    session.define_singleton_method(:register_turn_cancel_token) do
      token = super()
      token.define_singleton_method(:cancel!) do |reason = nil|
        token_cancelled_under_lock ||= state_mutex.owned?
        super(reason)
      end
      token
    end

    worker = session.start_turn("long task")
    assert_equal true, entered.pop(timeout: 2)
    assert_equal true, session.cancel_turn
    assert_equal true, token_cancelled_under_lock

    release << true
    worker.join(5)
  ensure
    release << true if release && release.empty?
    worker&.join(2)
    session&.dispose!
  end

  def test_dispose_waits_for_worker_registration_race
    registration_started = Queue.new
    release_registration = Queue.new
    provider = ScriptedProvider.new([lambda { |_messages, _opts|
                                       sleep 0.4
                                       "done"
                                     }])
    session = build_session(provider)
    session.define_singleton_method(:register_worker_thread) do |thread|
      registration_started << true
      release_registration.pop
      super(thread)
    end

    starter = Thread.new { session.start_turn("task") }
    assert_equal true, registration_started.pop(timeout: 2)
    disposer = Thread.new { session.dispose! }
    sleep 0.1

    refute_predicate session.runtime_manager, :disposed?, "Runtime disposed before worker registration completed"

    release_registration << true
    assert disposer.join(5)
    worker = starter.value
    refute_predicate worker, :alive?
    assert_predicate session.runtime_manager, :disposed?
  ensure
    release_registration << true if release_registration && release_registration.empty?
    disposer&.join(5)
    starter&.join(5)
    session&.dispose!
  end

  def test_start_autonomous_notice_turn_keeps_wake_queue_when_session_disposed
    session = build_session(ScriptedProvider.new(["unused"]))
    notice = { kind: :completed, id: "sub-1", role: "dev", state: "completed" }
    session.subagent_notice_router.requeue_pending_wake_notices([notice])
    session.dispose!

    assert_nil session.start_autonomous_notice_turn
    assert_predicate session.subagent_notice_router, :pending_wake_notices?
    assert_equal [notice], session.subagent_notice_router.drain_pending_wake_notices!
    refute_predicate session, :turn_active?
  ensure
    session&.dispose!
  end

  def test_start_autonomous_notice_turn_requeues_when_thread_spawn_fails
    provider = ScriptedProvider.new(["recovered"])
    session = build_session(provider)
    notice = { kind: :completed, id: "sub-1", role: "dev", state: "completed" }
    session.subagent_notice_router.requeue_pending_wake_notices([notice])
    threads_before = Thread.list.size

    Thread.stub(:new, ->(*) { raise ThreadError, "simulated thread creation failure" }) do
      assert_nil session.start_autonomous_notice_turn
    end

    assert_equal threads_before, Thread.list.size, "Spawning failure left a worker thread behind"
    assert_equal "sub-1:completed", session.subagent_notice_router.pending_wake_roster
    refute_predicate session, :turn_active?
    refute_predicate session, :autonomous_turn?

    # Turn slot was released: a subsequent user turn succeeds and settles the wake.
    worker = session.start_turn("next turn")
    assert worker.join(5)
    refute_predicate session, :turn_active?
    refute_predicate session.subagent_notice_router, :pending_wake_notices?
    replies = session.conversation_history.filter_map { |row| row[:content] if row[:role] == "assistant" }
    assert_equal ["recovered"], replies
  ensure
    session&.dispose!
  end

  def test_concurrent_autonomous_notice_drains_do_not_strand_wake
    session = nil
    notice_a = { kind: :completed, id: "sub-a", role: "dev", state: "completed" }
    notice_b = { kind: :completed, id: "sub-b", role: "dev", state: "completed" }
    first_drain_done = Queue.new
    first_roster_entered = Queue.new
    release_first_roster = Queue.new
    provider_entered = Queue.new
    release_winner = Queue.new
    enqueued_second = false

    winner_responder = lambda do |_messages, _opts|
      provider_entered << true
      release_winner.pop
      "first wake done"
    end
    provider = ScriptedProvider.new([winner_responder, "second wake done"])
    session = build_session(provider)
    router = session.subagent_notice_router
    session.inject_notice_into_history(notice_a)
    session.inject_notice_into_history(notice_b)
    router.requeue_pending_wake_notices([notice_a])

    # Enqueue a second notice right after the first drain so two concurrent
    # drains could each claim a distinct non-empty batch before start_turn.
    router.define_singleton_method(:drain_pending_wake_notices!) do
      drained = super()
      unless enqueued_second || drained.empty?
        enqueued_second = true
        requeue_pending_wake_notices([notice_b])
        first_drain_done << true
      end
      drained
    end

    roster_calls = 0
    router.define_singleton_method(:format_wake_roster) do |notices|
      roster_calls += 1
      if roster_calls == 1
        first_roster_entered << true
        release_first_roster.pop
      end
      super(notices)
    end

    first = Thread.new { session.start_autonomous_notice_turn }
    assert_equal true, first_drain_done.pop(timeout: 2)
    assert_equal true, first_roster_entered.pop(timeout: 2)

    second = Thread.new { session.start_autonomous_notice_turn }
    # Either the guarded drain defers to the claimed slot (second finishes
    # without a turn), or it starts the winning turn and blocks the provider.
    wait_until(timeout: 2.0) { !second.alive? || !provider_entered.empty? }
    release_first_roster << true

    assert first.join(5), "first autonomous wake did not finish"
    assert second.join(5), "second autonomous wake did not finish"
    wait_until(timeout: 2.0) { !provider_entered.empty? }
    release_winner << true

    wait_until(timeout: 3.0) { !session.turn_active? && provider.calls.size == 2 }
    refute_predicate router, :pending_wake_notices?

    history = session.conversation_history.map { |row| row[:content] }.join("\n")
    assert_includes history, "sub-a"
    assert_includes history, "sub-b"
    assert_includes history, "second wake done"
  ensure
    release_first_roster << true if release_first_roster && release_first_roster.empty?
    release_winner << true if release_winner && release_winner.empty?
    session&.dispose!
  end

  def test_stranded_notice_triggers_wake_after_synchronous_run_turn
    session = nil
    responder = lambda do |_messages, _opts|
      session.active_loop.enqueue_subagent_notice(
        kind: :completed, id: "sub-9", role: "dev", state: "completed"
      )
      "done"
    end
    provider = ScriptedProvider.new([responder, "wake done"])
    session = build_session(provider)

    session.run_turn("hi")

    wait_until(timeout: 3.0) { provider.calls.size == 2 }
    wait_until(timeout: 3.0) { !session.turn_active? }
    refute_predicate session.subagent_notice_router, :pending_wake_notices?
    assert_includes session.conversation_history.map { |row| row[:content] }.join("\n"), "wake done"
  ensure
    session&.dispose!
  end

  private

  # Temporarily rebinds a constant, restoring the original afterwards.
  # Minitest's Object#stub covers methods, not constants.
  def stub_const_value(owner, name, value)
    original = owner.const_get(name)
    owner.send(:remove_const, name)
    owner.const_set(name, value)
    yield
  ensure
    owner.send(:remove_const, name) if owner.const_defined?(name, false)
    owner.const_set(name, original)
  end
end
