# frozen_string_literal: true

require_relative "test_helper"
require_relative "support/scripted_provider"
require "json"
require "tmpdir"

class TestSubagentAutoApplied < Minitest::Test
  include Rack::Test::Methods

  def setup
    @tmpdir = Dir.mktmpdir("rubik-web-auto-applied-test")
    @snapshot_dir = File.join(@tmpdir, ".snapshots")
    @provider = ScriptedProvider.new(["ok"])
    @session_manager = Rubik::Web::SessionManager.new(
      default_root_dir: @tmpdir,
      provider: @provider,
      model: "scripted-model",
      snapshot_dir: @snapshot_dir
    )
    @session = @session_manager.create(id: "sess_auto_applied")
    @rack_app = Rubik::Web::App.build(session_manager: @session_manager).freeze.app
  end

  def teardown
    @session_manager.dispose_all!
    FileUtils.rm_rf(@tmpdir)
  end

  def app
    @rack_app
  end

  def drain_queue(queue, expected_count, timeout: 2.0)
    events = []
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    while events.size < expected_count && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
      ev = queue.pop(timeout: 0.05)
      events << ev if ev
    end
    events
  end

  def test_mid_run_auto_applied_forwards_buffer_updated
    queue = @session.broadcaster.subscribe
    history_before = @session.conversation_history.dup
    refute @session.subagent_notice_router.pending_wake_notices?

    @session.event_bus.emit(
      Rubik::Events::SUBAGENT_AUTO_APPLIED,
      { id: "sub-mid", role: "dev", state: "running", trigger: :post_tool, applied_files: ["lib/a.rb", " ", nil, "", "lib/b.rb"] }
    )
    @session.event_bus.emit(
      Rubik::Events::SUBAGENT_AUTO_APPLIED,
      { "id" => "sub-mid-str", "applied_files" => ["lib/c.rb"] }
    )

    events = drain_queue(queue, 2)
    assert_equal(["buffer_updated", "buffer_updated"], events.map { |ev| ev[:event] })
    assert_equal(
      { session_id: "sess_auto_applied", action: "auto_apply", reason: "subagent_auto_apply", applied: ["lib/a.rb", "lib/b.rb"] },
      events[0][:data]
    )
    assert_equal(
      { session_id: "sess_auto_applied", action: "auto_apply", reason: "subagent_auto_apply", applied: ["lib/c.rb"] },
      events[1][:data]
    )
    # Informational/non-waking with reactive_wakeup at its default (true):
    # no wake debt, no history injection, no subagent lifecycle tracker entry.
    refute @session.subagent_notice_router.pending_wake_notices?
    assert_equal history_before, @session.conversation_history
    assert_empty @session.subagent_tracker.snapshot
  ensure
    @session.broadcaster.unsubscribe(queue) if queue
  end

  def test_mid_run_auto_applied_without_applied_files_skips_buffer_updated
    queue = @session.broadcaster.subscribe

    [
      { id: "sub-none", role: "dev", state: "running", trigger: :post_tool },
      { id: "sub-nil", applied_files: nil },
      { id: "sub-empty", applied_files: [] },
      { id: "sub-blank", applied_files: ["", "   ", nil] },
      { id: "sub-string", applied_files: "lib/a.rb" }
    ].each { |payload| @session.event_bus.emit(Rubik::Events::SUBAGENT_AUTO_APPLIED, payload) }

    assert_empty drain_queue(queue, 1, timeout: 0.2)
  ensure
    @session.broadcaster.unsubscribe(queue) if queue
  end

  def test_mid_run_auto_applied_redacts_secrets
    queue = @session.broadcaster.subscribe
    key_canary = "sk-secret1234567890abcdef1234567890"
    env_canary = "sk-anothersecret1234567890abcdef"
    hidden_canary = "sk-hidden1234567890abcdef1234567890"

    @session.event_bus.emit(
      Rubik::Events::SUBAGENT_AUTO_APPLIED,
      {
        id: "sub-redact",
        role: "dev",
        state: "running",
        trigger: :post_tool,
        api_key: hidden_canary,
        applied_files: ["lib/ok.rb", "#{key_canary}.rb", "OPENAI_API_KEY=#{env_canary}"]
      }
    )

    events = drain_queue(queue, 1)
    assert_equal(["buffer_updated"], events.map { |ev| ev[:event] })

    events.each do |ev|
      json = JSON.generate(ev[:data])
      refute_includes json, key_canary
      refute_includes json, env_canary
      refute_includes json, hidden_canary
    end
    assert_equal ["lib/ok.rb", "***MASKED***.rb", "OPENAI_API_KEY=***MASKED***"], events[0][:data][:applied]

    get "/sessions/sess_auto_applied/subagents", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 200, last_response.status
    refute_includes last_response.body, key_canary
    refute_includes last_response.body, env_canary
    refute_includes last_response.body, hidden_canary
  ensure
    @session.broadcaster.unsubscribe(queue) if queue
  end

  def test_subagent_completed_still_forwards_raw_sse_event
    # SUBAGENT_COMPLETED is wake-worthy; keep the kill-switch local to this
    # regression check so the autonomous turn does not add unrelated SSE events.
    @session.config.set("subagents.reactive_wakeup", false)
    queue = @session.broadcaster.subscribe

    @session.event_bus.emit(
      Rubik::Events::SUBAGENT_COMPLETED,
      { id: "sub-done", state: "completed", applied_files: ["lib/done.rb"] }
    )

    events = drain_queue(queue, 2)
    assert_equal(["subagent_completed", "buffer_updated"], events.map { |ev| ev[:event] })
    assert_equal "sess_auto_applied", events[0][:data][:session_id]
    assert_equal ["lib/done.rb"], events[1][:data][:applied]
  ensure
    @session.broadcaster.unsubscribe(queue) if queue
  end

  def test_dispose_unsubscribes_auto_applied_listener
    shared_bus = Rubik::EventBus.new
    session = Rubik::Web::Session.new(
      id: "sess_disposable_auto_applied",
      root_dir: @tmpdir,
      provider: @provider,
      model: "scripted-model",
      snapshot_dir: @snapshot_dir,
      event_bus: shared_bus
    )
    queue = session.broadcaster.subscribe

    shared_bus.emit(
      Rubik::Events::SUBAGENT_AUTO_APPLIED,
      { id: "sub-before", applied_files: ["lib/before.rb"] }
    )
    assert_equal(
      ["buffer_updated"],
      drain_queue(queue, 1).map { |ev| ev[:event] }
    )

    session.dispose!
    assert_equal :close, queue.pop(timeout: 2.0)

    sentinel = Queue.new
    shared_bus.subscribe(Rubik::Events::UNIT_STATE_CHANGED) { |ev| sentinel.push(ev) }
    shared_bus.emit(Rubik::Events::SUBAGENT_AUTO_APPLIED, { id: "sub-after", applied_files: ["lib/after.rb"] })
    shared_bus.emit(Rubik::Events::UNIT_STATE_CHANGED, { unit_id: "sentinel" })
    refute_nil sentinel.pop(timeout: 2.0)
    assert_nil queue.pop(timeout: 0.05)
  ensure
    shared_bus&.stop
  end
end
