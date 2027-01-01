# frozen_string_literal: true

require_relative "test_helper"
require_relative "support/scripted_provider"
require "json"
require "tmpdir"

# Chunk-streaming provider for cooperative cancellation coverage: the
# first stream_chat call yields many slow chunks (the loop observes the
# cancellation token between chunks), later calls answer instantly so a
# follow-up turn can prove the session recovered.
class SlowStreamProvider < Rubik::LLM::BaseProvider
  def initialize(started:, chunks: 500, delay: 0.01)
    super()
    @started = started
    @chunks = chunks
    @delay = delay
    @calls = 0
    @mutex = Mutex.new
  end

  def stream_chat(messages, opts = {}, &block)
    return enum_for(:stream_chat, messages, opts) unless block

    call_number = @mutex.synchronize { @calls += 1 }
    if call_number > 1
      block.call(Rubik::LLM::Chunk.new(text_delta: "Recovered cleanly", done: false))
      block.call(Rubik::LLM::Chunk.new(done: true))
      return Rubik::LLM::Response.new(text: "Recovered cleanly", streamed: true)
    end

    signalled = false
    @chunks.times do |i|
      unless signalled
        signalled = true
        @started.push(true)
      end
      sleep @delay
      block.call(Rubik::LLM::Chunk.new(text_delta: "word#{i} ", done: false))
    end
    Rubik::LLM::Response.new(text: "finished", streamed: true)
  end
end

# Recording stand-in for the session subagent supervisor: cancel_turn only
# touches #cancel_owned on it, and session disposal calls #shutdown_all via
# the on_dispose hook registered at boot.
class RecordingSubagentSupervisor
  attr_reader :cancel_owned_calls

  def initialize
    @cancel_owned_calls = []
    @mutex = Mutex.new
  end

  def cancel_owned(token, timeout:)
    @mutex.synchronize { @cancel_owned_calls << { token: token, timeout: timeout } }
    nil
  end

  def shutdown_all
    nil
  end
end

class TestTurnCancellation < Minitest::Test
  include Rack::Test::Methods

  def setup
    @tmpdir = Dir.mktmpdir("rubik-web-cancel-test")
    @snapshot_dir = File.join(@tmpdir, ".snapshots")
    @provider = ScriptedProvider.new(["Follow-up ok"])
    @session_manager = Rubik::Web::SessionManager.new(
      default_root_dir: @tmpdir,
      provider: @provider,
      model: "scripted-model",
      snapshot_dir: @snapshot_dir
    )
    @session = @session_manager.create(id: "sess_cancel")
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

  def test_cancel_requires_csrf
    post "/sessions/sess_cancel/cancel",
         "{}",
         { "HTTP_HOST" => "127.0.0.1", "CONTENT_TYPE" => "application/json" }

    assert_equal 403, last_response.status
  end

  def test_cancel_returns_404_for_unknown_session
    token = fetch_csrf_token

    post "/sessions/unknown/cancel",
         "{}",
         {
           "HTTP_HOST" => "127.0.0.1",
           "CONTENT_TYPE" => "application/json",
           "HTTP_X_CSRF_TOKEN" => token
         }

    assert_equal 404, last_response.status
  end

  def test_cancel_when_idle_is_idempotent
    token = fetch_csrf_token

    post "/sessions/sess_cancel/cancel",
         "{}",
         {
           "HTTP_HOST" => "127.0.0.1",
           "CONTENT_TYPE" => "application/json",
           "HTTP_X_CSRF_TOKEN" => token
         }

    assert_equal 200, last_response.status
    body = JSON.parse(last_response.body)
    assert_equal "sess_cancel", body["session_id"]
    assert_equal false, body["cancelled"]
  end

  # Issue #77: an idle /cancel must not cancel background/subagent approvals
  # that are pending outside any active turn.
  def test_idle_cancel_preserves_pending_background_approvals
    token = fetch_csrf_token
    worker = Thread.new do
      @session.request_approval(kind: "approval", title: "Background approval", timeout: 5)
    end
    pending = wait_until(timeout: 2.0, message: "Timed out waiting for pending approval") do
      @session.approval_broker.pending.first
    end

    post "/sessions/sess_cancel/cancel",
         "{}",
         {
           "HTTP_HOST" => "127.0.0.1",
           "CONTENT_TYPE" => "application/json",
           "HTTP_X_CSRF_TOKEN" => token
         }

    assert_equal 200, last_response.status
    assert_equal false, JSON.parse(last_response.body)["cancelled"]
    remaining_ids = @session.approval_broker.pending.map { |entry| entry[:id] }
    assert_equal [pending[:id]], remaining_ids

    post "/sessions/sess_cancel/approvals/#{pending[:id]}",
         JSON.generate(decision: "approve"),
         {
           "HTTP_HOST" => "127.0.0.1",
           "CONTENT_TYPE" => "application/json",
           "HTTP_X_CSRF_TOKEN" => token
         }
    assert_equal 200, last_response.status
    assert worker.join(3), "Background approval worker never returned after resolve"
    assert_equal "approve", worker.value[:decision]
  ensure
    @session.approval_broker.cancel_all!
    join_or_kill(worker)
  end

  def test_cancel_active_turn_emits_turn_cancelled_and_allows_next_turn
    started = Queue.new
    slow_provider = SlowStreamProvider.new(started: started)
    session = @session_manager.create(id: "sess_blocking", provider: slow_provider)
    token = fetch_csrf_token

    queue = session.broadcaster.subscribe

    post "/sessions/sess_blocking/turns",
         JSON.generate(prompt: "long running task"),
         {
           "HTTP_HOST" => "127.0.0.1",
           "CONTENT_TYPE" => "application/json",
           "HTTP_X_CSRF_TOKEN" => token
         }
    assert_equal 202, last_response.status

    assert_equal true, started.pop(timeout: 2)
    assert_predicate session, :turn_active?

    post "/sessions/sess_blocking/cancel",
         "{}",
         {
           "HTTP_HOST" => "127.0.0.1",
           "CONTENT_TYPE" => "application/json",
           "HTTP_X_CSRF_TOKEN" => token
         }

    assert_equal 200, last_response.status
    body = JSON.parse(last_response.body)
    assert_equal "sess_blocking", body["session_id"]
    assert_equal true, body["cancelled"]

    wait_until(timeout: 3.0) { !session.turn_active? }
    refute_predicate session, :turn_active?

    events = []
    events << queue.pop(true) until queue.empty?
    event_names = events.map { |ev| ev[:event] }

    assert_includes event_names, "turn_started"
    assert_includes event_names, "turn_cancelled"
    assert_equal 1, event_names.count("turn_cancelled")
    refute_includes event_names, "turn_completed"
    refute_includes event_names, "turn_error"

    cancelled_event = events.find { |ev| ev[:event] == "turn_cancelled" }
    assert_equal "Turn cancelled by user", cancelled_event[:data][:reason]

    # Subsequent turn should execute cleanly
    worker = session.start_turn("second task")
    worker.join(5)
    refute_predicate session, :turn_active?

    next_events = []
    next_events << queue.pop(true) until queue.empty?
    assert_includes next_events.map { |ev| ev[:event] }, "turn_completed"
  ensure
    session&.broadcaster&.unsubscribe(queue) if defined?(queue) && queue
  end

  def test_cancel_turn_stops_owned_subagents_through_supervisor
    started = Queue.new
    slow_provider = SlowStreamProvider.new(started: started)
    session = @session_manager.create(id: "sess_cancel_owned", provider: slow_provider)
    supervisor = RecordingSubagentSupervisor.new
    session.instance_variable_set(:@subagent_supervisor, supervisor)

    worker = session.start_turn("long running task")
    assert_equal true, started.pop(timeout: 2)

    assert_equal true, session.cancel_turn

    worker.join(5)
    refute_predicate worker, :alive?
    assert_equal 1, supervisor.cancel_owned_calls.size

    call = supervisor.cancel_owned_calls.first
    assert_predicate call[:token], :cancelled?
    assert_operator call[:timeout], :>=, 0.05
    assert_operator call[:timeout], :<=, 30.0
  end

  def test_index_renders_stop_button
    get "/", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 200, last_response.status
    assert_includes last_response.body, 'id="btn-stop"'
  end

  def test_run_turn_resets_cancel_requested_on_cancellation
    entered = Queue.new
    release = Queue.new
    provider = ScriptedProvider.new([
                                      lambda do |_messages, _opts|
                                        entered.push(true)
                                        release.pop
                                        "done"
                                      end
                                    ])
    session = @session_manager.create(id: "sess_sync_cancel", provider: provider)

    outcome = Queue.new
    worker = Thread.new do
      session.run_turn("sync task")
      outcome.push(:completed)
    rescue StandardError => e
      outcome.push(e.class)
    end
    assert_equal true, entered.pop(timeout: 2)
    assert_equal true, session.cancel_turn
    assert_predicate session, :cancel_requested?

    release.push(true)
    worker.join(3)
    refute_predicate session, :turn_active?
    refute_predicate session, :cancel_requested?
    assert_equal Rubik::Web::Session::TurnCancelledError, outcome.pop(true)
  end

  # Issue #54: the TASK_CANCELLATION coeffect is per-turn. After a turn
  # completes, errors, or is cancelled, no stale token may remain visible
  # to the next turn's readers.
  def test_cancel_coeffect_removed_after_completed_turn_and_next_turn_gets_own_token
    observed = []
    session_ctx = nil
    responses = [
      lambda { |_messages, _opts|
        observed << Rubik::Coeffects.get(session_ctx, Rubik::Coeffects::TASK_CANCELLATION)
        "First ok"
      },
      lambda { |_messages, _opts|
        observed << Rubik::Coeffects.get(session_ctx, Rubik::Coeffects::TASK_CANCELLATION)
        "Second ok"
      }
    ]
    provider = ScriptedProvider.new(responses)
    session = @session_manager.create(id: "sess_cancel_fresh", provider: provider)
    session_ctx = session.context

    session.run_turn("first task")
    assert_nil cancel_coeffect_for(session), "TASK_CANCELLATION leaked after a completed turn"

    session.run_turn("second task")
    assert_nil cancel_coeffect_for(session), "TASK_CANCELLATION leaked after the second turn"

    assert_equal 2, observed.size
    assert_instance_of Rubik::Orchestrator::TaskCancellation, observed[0]
    assert_instance_of Rubik::Orchestrator::TaskCancellation, observed[1]
    refute_same observed[0], observed[1], "second turn must observe its own token, not a stale one"
    refute_predicate observed[0], :cancelled?
    refute_predicate observed[1], :cancelled?
  end

  def test_cancel_coeffect_removed_after_provider_error
    provider = ScriptedProvider.new([->(_messages, _opts) { raise "provider exploded" }])
    session = @session_manager.create(id: "sess_cancel_error", provider: provider)

    assert_raises(RuntimeError) { session.run_turn("boom task") }
    assert_nil cancel_coeffect_for(session), "TASK_CANCELLATION leaked after a failed turn"
  end

  def test_cancel_coeffect_removed_when_turn_setup_fails_before_loop
    provider = ScriptedProvider.new(["never used"])
    session = @session_manager.create(id: "sess_cancel_setup", provider: provider)
    session.define_singleton_method(:run_loop_with_cleanup) { |*_args, **_kw| raise "setup exploded" }

    assert_raises(RuntimeError) { session.run_turn("setup task") }
    assert_nil cancel_coeffect_for(session), "TASK_CANCELLATION leaked when setup failed before the loop"
  end

  def test_cancel_coeffect_visible_mid_turn_cancelled_and_removed_after_cancel
    started = Queue.new
    slow_provider = SlowStreamProvider.new(started: started)
    session = @session_manager.create(id: "sess_cancel_mid", provider: slow_provider)

    worker = session.start_turn("long running task")
    assert_equal true, started.pop(timeout: 2)

    mid_turn_token = cancel_coeffect_for(session)
    assert_instance_of Rubik::Orchestrator::TaskCancellation, mid_turn_token

    assert_equal true, session.cancel_turn
    assert_predicate mid_turn_token, :cancelled?
    assert_equal "Turn cancelled by user", mid_turn_token.reason

    worker.join(5)
    refute_predicate worker, :alive?
    assert_nil cancel_coeffect_for(session), "TASK_CANCELLATION leaked after a cancelled turn"
  end

  def test_cancel_coeffect_removed_after_bang_turn
    session = @session_manager.create(id: "sess_cancel_bang")

    session.run_turn("!status")

    assert_nil cancel_coeffect_for(session), "TASK_CANCELLATION leaked after a bang turn"
  end

  # Issue #67: a cancel arriving in the post-loop finalization window must
  # never be acknowledged alongside TURN_FINISHED, an assistant reply, or a
  # completion auto-apply disk flush.
  def test_cancel_after_reply_recording_skips_turn_finished_and_auto_apply
    file_path = File.join(@tmpdir, "staged.txt")
    File.write(file_path, "original\n")
    session = @session_manager.create(
      id: "sess_finalize_cancel",
      provider: ScriptedProvider.new(["Reply after cancel"])
    )
    session.set_auto_apply_mode!("on_finish")
    session.buffer_manager.write("staged.txt", "staged\n")
    queue = session.broadcaster.subscribe
    bus_events = []
    listener = session.event_bus.subscribe(Rubik::Events::TURN_FINISHED) { |payload| bus_events << payload }

    # Deterministic race: cancel lands after record_assistant_reply! and
    # just before the terminal claim.
    observed_cancel = nil
    session.define_singleton_method(:claim_turn_finalization!) do
      observed_cancel = cancel_turn
      super()
    end

    worker = session.start_turn("finish race")
    assert worker.join(5), "Turn worker did not finish"
    assert_equal true, observed_cancel

    events = []
    events << queue.pop(true) until queue.empty?
    names = events.map { |ev| ev[:event] }
    assert_includes names, "turn_cancelled"
    refute_includes names, "turn_completed"
    refute_includes names, "turn_finished"
    refute_includes names, "auto_apply_failed"
    assert_empty bus_events
    assert_equal "original\n", File.read(file_path), "Cancelled turn must not flush staged edits"
  ensure
    session&.event_bus&.unsubscribe(Rubik::Events::TURN_FINISHED, listener) if defined?(listener) && listener
    session&.broadcaster&.unsubscribe(queue) if defined?(queue) && queue
  end

  def test_cancel_after_terminal_claim_is_refused_and_completion_is_consistent
    file_path = File.join(@tmpdir, "staged.txt")
    File.write(file_path, "original\n")
    session = @session_manager.create(
      id: "sess_post_claim_cancel",
      provider: ScriptedProvider.new(["Completed reply"])
    )
    session.set_auto_apply_mode!("on_finish")
    session.buffer_manager.write("staged.txt", "staged\n")
    queue = session.broadcaster.subscribe

    # Cancel lands after the terminal claim, right before auto-apply.
    observed_cancel = nil
    session.define_singleton_method(:apply_auto_apply_on_finish!) do
      observed_cancel = cancel_turn
      super()
    end

    worker = session.start_turn("post claim race")
    assert worker.join(5), "Turn worker did not finish"
    assert_equal false, observed_cancel, "Claimed terminal outcome must refuse late cancellation"

    events = []
    events << queue.pop(true) until queue.empty?
    names = events.map { |ev| ev[:event] }
    assert_includes names, "turn_completed"
    refute_includes names, "turn_cancelled"
    assert_equal "staged\n", File.read(file_path)
  ensure
    session&.broadcaster&.unsubscribe(queue) if defined?(queue) && queue
  end

  def test_cancel_with_empty_assistant_reply_still_skips_turn_finished_and_auto_apply
    file_path = File.join(@tmpdir, "staged.txt")
    File.write(file_path, "original\n")
    session = @session_manager.create(id: "sess_empty_reply_cancel", provider: ScriptedProvider.new([""]))
    session.set_auto_apply_mode!("on_finish")
    session.buffer_manager.write("staged.txt", "staged\n")
    queue = session.broadcaster.subscribe
    bus_events = []
    listener = session.event_bus.subscribe(Rubik::Events::TURN_FINISHED) { |payload| bus_events << payload }

    session.define_singleton_method(:record_assistant_reply!) do |result|
      cancel_turn
      super(result)
    end

    worker = session.start_turn("empty reply race")
    assert worker.join(5), "Turn worker did not finish"

    events = []
    events << queue.pop(true) until queue.empty?
    names = events.map { |ev| ev[:event] }
    assert_includes names, "turn_cancelled"
    refute_includes names, "turn_completed"
    refute_includes names, "turn_finished"
    assert_empty bus_events
    assert_equal "original\n", File.read(file_path)
  ensure
    session&.event_bus&.unsubscribe(Rubik::Events::TURN_FINISHED, listener) if defined?(listener) && listener
    session&.broadcaster&.unsubscribe(queue) if defined?(queue) && queue
  end

  # Issue #67 (F1): bang turns bypass execute_turn's claim, so a cancel landing
  # after record_assistant_reply! must still route through the cancelled
  # terminal path and must not run !clear's conversation wipe.
  def test_bang_cancel_after_reply_recording_takes_cancelled_path_without_clearing
    session = @session_manager.create(id: "sess_bang_finalize_cancel")
    queue = session.broadcaster.subscribe
    bus_events = []
    listener = session.event_bus.subscribe(Rubik::Events::TURN_FINISHED) { |payload| bus_events << payload }

    observed_cancel = nil
    session.define_singleton_method(:record_assistant_reply!) do |result|
      super(result)
      observed_cancel = cancel_turn
    end

    worker = session.start_turn("!clear")
    assert worker.join(5), "Bang turn worker did not finish"
    assert_equal true, observed_cancel

    events = []
    events << queue.pop(true) until queue.empty?
    names = events.map { |ev| ev[:event] }
    assert_includes names, "turn_cancelled"
    refute_includes names, "turn_completed"
    assert_empty bus_events
    # The !clear confirmation was recorded before the cancel landed; skipping
    # the post-claim clear_conversation! keeps it in the transcript.
    roles = session.conversation_history.map { |row| row[:role] }
    assert_equal ["assistant"], roles
    assert_includes session.conversation_history.first[:content], "Cleared"
  ensure
    session&.event_bus&.unsubscribe(Rubik::Events::TURN_FINISHED, listener) if defined?(listener) && listener
    session&.broadcaster&.unsubscribe(queue) if defined?(queue) && queue
  end

  def test_bang_cancel_after_terminal_claim_is_refused_and_clear_runs
    session = @session_manager.create(id: "sess_bang_post_claim_cancel")
    queue = session.broadcaster.subscribe

    observed_cancel = nil
    session.define_singleton_method(:claim_turn_finalization!) do
      super().tap { |claimed| observed_cancel = cancel_turn if claimed }
    end

    worker = session.start_turn("!clear")
    assert worker.join(5), "Bang turn worker did not finish"
    assert_equal false, observed_cancel, "Claimed bang terminal outcome must refuse late cancellation"

    events = []
    events << queue.pop(true) until queue.empty?
    names = events.map { |ev| ev[:event] }
    assert_includes names, "turn_completed"
    refute_includes names, "turn_cancelled"
    assert_empty session.conversation_history
  ensure
    session&.broadcaster&.unsubscribe(queue) if defined?(queue) && queue
  end

  private

  def cancel_coeffect_for(session)
    Rubik::Coeffects.get(session.context, Rubik::Coeffects::TASK_CANCELLATION)
  end
end
