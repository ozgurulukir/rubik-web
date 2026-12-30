# frozen_string_literal: true

require_relative "test_helper"
require_relative "support/scripted_provider"
require "json"
require "tmpdir"

class TestSubagents < Minitest::Test
  include Rack::Test::Methods

  def setup
    @tmpdir = Dir.mktmpdir("rubik-web-subagents-test")
    @snapshot_dir = File.join(@tmpdir, ".snapshots")
    @provider = ScriptedProvider.new(["ok"])
    @session_manager = Rubik::Web::SessionManager.new(
      default_root_dir: @tmpdir,
      provider: @provider,
      model: "scripted-model",
      snapshot_dir: @snapshot_dir
    )
    @session = @session_manager.create(id: "sess_subagents")
    # Wake behavior is covered by test_subagent_wake.rb; keep these
    # forwarding/tracker tests free of autonomous turns.
    @session.config.set("subagents.reactive_wakeup", false)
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

  def drain_queue(queue, expected_count, timeout: 2.0)
    events = []
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    while events.size < expected_count && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
      ev = queue.pop(timeout: 0.05)
      events << ev if ev
    end
    events
  end

  def test_subagent_events_forward_to_sse_and_update_endpoint
    queue = @session.broadcaster.subscribe

    @session.event_bus.emit(Rubik::Events::SUBAGENT_STARTED, { id: "sub-0", role: "reviewer", state: "pending" })
    @session.event_bus.emit(
      Rubik::Events::SUBAGENT_STATE_CHANGED,
      { id: "sub-0", role: "reviewer", from_state: "pending", to_state: "running" }
    )
    @session.event_bus.emit(Rubik::Events::SUBAGENT_COMPLETED, { subagent_id: "sub-1", summary: "Finished analysis" })
    @session.event_bus.emit(Rubik::Events::SUBAGENT_ERROR_PAUSED, { subagent_id: "sub-2", error: "Rate limit hit" })
    @session.event_bus.emit(Rubik::Events::SUBAGENT_MESSAGE_TO_PARENT, { subagent_id: "sub-3", message: "Found 2 issues" })
    @session.event_bus.emit(Rubik::Events::UNIT_STATE_CHANGED, { unit_id: "unit-4", state: "running" })

    events = drain_queue(queue, 6)
    assert_equal 6, events.size
    assert_equal(
      [
        "subagent_started", "subagent_state_changed",
        "subagent_completed", "subagent_error_paused", "subagent_message_to_parent", "unit_state_changed"
      ],
      events.map { |ev| ev[:event] }
    )

    get "/sessions/sess_subagents/subagents", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 200, last_response.status
    body = JSON.parse(last_response.body)
    assert_equal "sess_subagents", body["session_id"]
    assert_equal 6, body["subagents"].size
    assert_equal(["sub-0", "sub-0", "sub-1", "sub-2", "sub-3", "unit-4"], body["subagents"].map { |entry| entry["id"] })
    assert_equal(
      ["pending", "running", "completed", "error_paused", "message", "running"],
      body["subagents"].map { |entry| entry["status"] }
    )
    assert_equal "pending", body["subagents"][0]["summary"]
    assert_equal "pending → running", body["subagents"][1]["summary"]
  ensure
    @session.broadcaster.unsubscribe(queue) if queue
  end

  def test_sensitive_keys_are_stripped_from_sse_and_json_output
    queue = @session.broadcaster.subscribe

    @session.event_bus.emit(
      Rubik::Events::SUBAGENT_MESSAGE_TO_PARENT,
      {
        subagent_id: "sub-sec",
        message: "Safe message",
        api_key: "sk-secret-123",
        auth_token: "tok-456",
        nested: {
          password: "pw-789",
          client_secret: "cs-000",
          authorization: "Bearer xyz",
          safe_field: "visible"
        }
      }
    )

    events = drain_queue(queue, 1)
    assert_equal 1, events.size
    sse_json = JSON.generate(events.first[:data])
    refute_includes sse_json, "sk-secret-123"
    refute_includes sse_json, "tok-456"
    refute_includes sse_json, "pw-789"
    refute_includes sse_json, "cs-000"
    refute_includes sse_json, "Bearer xyz"
    assert_includes sse_json, "visible"

    get "/sessions/sess_subagents/subagents", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 200, last_response.status
    refute_includes last_response.body, "sk-secret-123"
    refute_includes last_response.body, "tok-456"
    refute_includes last_response.body, "pw-789"
    refute_includes last_response.body, "cs-000"
    refute_includes last_response.body, "Bearer xyz"
    assert_includes last_response.body, "visible"
  ensure
    @session.broadcaster.unsubscribe(queue) if queue
  end

  def test_unknown_session_returns_404
    get "/sessions/unknown_session/subagents", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 404, last_response.status
  end

  def test_context_flow_events_forward_to_sse_and_snapshot
    queue = @session.broadcaster.subscribe

    @session.event_bus.emit(:subagent_budget_exhausted, { id: "sub-b", role: "dev", state: "waiting_budget", max_steps: 10, step: 10 })
    @session.event_bus.emit(:subagent_context_compacted, { id: "sub-c", role: "dev", state: "running", reason: "history too long" })
    @session.event_bus.emit(:subagent_auto_apply_failed, { id: "sub-a", role: "dev", state: "completed", reason: "merge conflict" })
    @session.event_bus.emit(:subagent_question, { id: "sub-q", role: "dev", state: "waiting_input", question_id: "q-1", reason: "Which env?", timeout: 60 })

    events = drain_queue(queue, 4)
    assert_equal 4, events.size
    assert_equal(
      ["subagent_budget_exhausted", "subagent_context_compacted", "subagent_auto_apply_failed", "subagent_question"],
      events.map { |ev| ev[:event] }
    )

    get "/sessions/sess_subagents/subagents", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 200, last_response.status
    entries = JSON.parse(last_response.body)["subagents"]
    statuses = entries.map { |entry| entry["status"] }
    assert_equal ["waiting_budget", "running", "completed", "waiting_input"], statuses
    assert_equal "history too long", entries[1]["summary"]
    assert_equal "Which env?", entries[3]["summary"]
  ensure
    @session.broadcaster.unsubscribe(queue) if queue
  end

  def test_subagent_state_changed_uses_transition_for_status_and_summary
    @session.event_bus.emit(
      Rubik::Events::SUBAGENT_STATE_CHANGED,
      { id: "sub-t", role: "reviewer", from_state: :spawning, to_state: :running, reason: "started" }
    )

    get "/sessions/sess_subagents/subagents", {}, { "HTTP_HOST" => "127.0.0.1" }
    entry = JSON.parse(last_response.body)["subagents"].last
    assert_equal "sub-t", entry["id"]
    assert_equal "running", entry["status"]
    assert_equal "spawning → running — started", entry["summary"]
  end

  def test_subagent_lifecycle_events_default_status_and_redact_secrets
    queue = @session.broadcaster.subscribe
    secret = "sk-lifecycle-secret-1234567890abcdef"

    @session.event_bus.emit(Rubik::Events::SUBAGENT_STARTED, { id: "sub-life-1", role: "dev", api_key: secret })
    @session.event_bus.emit(
      Rubik::Events::SUBAGENT_STATE_CHANGED,
      { id: "sub-life-2", role: "dev", authorization: "Bearer #{secret}" }
    )

    events = drain_queue(queue, 2)
    assert_equal(["subagent_started", "subagent_state_changed"], events.map { |ev| ev[:event] })
    events.each { |ev| refute_includes JSON.generate(ev[:data]), secret }

    get "/sessions/sess_subagents/subagents", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 200, last_response.status
    refute_includes last_response.body, secret
    entries = JSON.parse(last_response.body)["subagents"]
    assert_equal "started", entries[0]["status"]
    assert_equal "updated", entries[1]["status"]
  ensure
    @session.broadcaster.unsubscribe(queue) if queue
  end

  def test_unit_state_changed_uses_transition_for_status_and_summary
    @session.event_bus.emit(
      Rubik::Events::UNIT_STATE_CHANGED,
      { unit_id: "unit-1", type: "subagent", from_state: "pending", to_state: "active", reason: "spawned" }
    )

    get "/sessions/sess_subagents/subagents", {}, { "HTTP_HOST" => "127.0.0.1" }
    entry = JSON.parse(last_response.body)["subagents"].last
    assert_equal "unit-1", entry["id"]
    assert_equal "active", entry["status"]
    assert_equal "pending → active — spawned", entry["summary"]
  end

  def test_message_to_parent_uses_sender_id_as_group_id
    @session.event_bus.emit(
      Rubik::Events::SUBAGENT_MESSAGE_TO_PARENT,
      { sender_id: "sub-9", recipient: "root", message: "hello parent" }
    )

    get "/sessions/sess_subagents/subagents", {}, { "HTTP_HOST" => "127.0.0.1" }
    entry = JSON.parse(last_response.body)["subagents"].last
    assert_equal "sub-9", entry["id"]
    assert_equal "hello parent", entry["summary"]
  end

  def test_live_snapshot_is_empty_without_instances
    get "/sessions/sess_subagents/subagents", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 200, last_response.status
    assert_equal [], JSON.parse(last_response.body)["live"]
  end

  def test_live_snapshot_serializes_instances_safely
    fake = Struct.new(:prompt, keyword_init: true) do
      def to_h
        {
          id: "live-1", role: "reviewer", type: "review", state: "running",
          current_step: 3, max_steps: 10, started_at: "2026-01-01T00:00:00Z",
          uptime_seconds: 42.0, operation: "read_file",
          result: "x" * 5000, api_key: "sk-secret-live"
        }
      end
    end.new(prompt: "Review the auth module")
    @session.subagent_supervisor.define_singleton_method(:list) { [fake] }

    get "/sessions/sess_subagents/subagents", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 200, last_response.status
    refute_includes last_response.body, "sk-secret-live"

    live = JSON.parse(last_response.body)["live"]
    assert_equal 1, live.size
    assert_equal "live-1", live[0]["id"]
    assert_equal "running", live[0]["state"]
    assert_equal "Review the auth module", live[0]["prompt"]
    assert_equal 4000, live[0]["result"].length
  end

  def test_live_snapshot_serializes_queued_specs_without_to_h
    fake = Class.new do
      def initialize
        @id = "queued-1"
        @parent_id = "root"
        @role = "dev"
        @type_name = "implement"
        @prompt = "Do the thing"
        @state = :queued
        @max_steps = 8
      end
      attr_reader :id, :parent_id, :role, :type_name, :prompt, :state, :max_steps
    end.new
    @session.subagent_supervisor.define_singleton_method(:list) { [fake] }

    get "/sessions/sess_subagents/subagents", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 200, last_response.status

    live = JSON.parse(last_response.body)["live"]
    assert_equal 1, live.size
    assert_equal "queued-1", live[0]["id"]
    assert_equal "queued", live[0]["state"]
    assert_equal "Do the thing", live[0]["prompt"]
    assert_equal 8, live[0]["max_steps"]
  end

  def test_tracker_ring_buffer_is_bounded
    tracker = Rubik::Web::SubagentTracker.new(max_events: 3)
    5.times { |i| tracker.record(Rubik::Events::UNIT_STATE_CHANGED, { unit_id: "u-#{i}", state: "done" }) }

    snap = tracker.snapshot
    assert_equal 3, snap.size
    assert_equal(["u-2", "u-3", "u-4"], snap.map { |entry| entry[:id] })
  end

  def test_session_dispose_unsubscribes_event_bus_listeners_cleanly
    shared_bus = Rubik::EventBus.new
    session = Rubik::Web::Session.new(
      id: "sess_disposable",
      root_dir: @tmpdir,
      provider: @provider,
      model: "scripted-model",
      snapshot_dir: @snapshot_dir,
      event_bus: shared_bus
    )
    session.config.set("subagents.reactive_wakeup", false)

    shared_bus.emit(Rubik::Events::SUBAGENT_COMPLETED, { subagent_id: "before-dispose" })
    wait_until(timeout: 2.0) { !session.subagent_tracker.snapshot.empty? }
    assert_equal 1, session.subagent_tracker.snapshot.size

    session.dispose!

    sentinel = Queue.new
    shared_bus.subscribe(Rubik::Events::UNIT_STATE_CHANGED) { |ev| sentinel.push(ev) }
    shared_bus.emit(Rubik::Events::SUBAGENT_STARTED, { id: "after-dispose-0" })
    shared_bus.emit(Rubik::Events::SUBAGENT_STATE_CHANGED, { id: "after-dispose-s", from_state: :pending, to_state: :running })
    shared_bus.emit(Rubik::Events::SUBAGENT_COMPLETED, { subagent_id: "after-dispose" })
    shared_bus.emit(Rubik::Events::SUBAGENT_ERROR_PAUSED, { subagent_id: "after-dispose-2" })
    shared_bus.emit(Rubik::Events::SUBAGENT_MESSAGE_TO_PARENT, { subagent_id: "after-dispose-3" })
    shared_bus.emit(Rubik::Events::UNIT_STATE_CHANGED, { unit_id: "after-dispose-4" })
    refute_nil sentinel.pop(timeout: 2.0)

    assert_equal 1, session.subagent_tracker.snapshot.size
    assert_equal(["before-dispose"], session.subagent_tracker.snapshot.map { |e| e[:id] })
  ensure
    shared_bus&.stop
  end

  def test_session_wires_subagent_supervisor_and_shell_commands
    assert_instance_of Rubik::Orchestrator::Subagent::Supervisor, @session.subagent_supervisor
    assert_same @session.subagent_supervisor, @session.shell.subagent_supervisor
    assert_same @session.subagent_supervisor,
                @session.runtime_manager.context.resolve(Rubik::Coeffects::SUBAGENT_SUPERVISOR)
    assert_same @session.tool_registry, @session.subagent_supervisor.tool_registry
    assert_instance_of Rubik::REPL::CommandRegistry, @session.shell.command_registry
    assert_same @session.headless_commands.runner, @session.shell.command_runner
    assert_equal @session.headless_commands.registry.names.sort, @session.shell.commands.keys.sort
  end

  def test_inspect_runtime_tool_succeeds_with_shell_facade
    tool = @session.tool_registry.get("inspect_runtime")
    refute_nil tool
    result = tool.execute({})
    refute_includes result.to_s, "NoMethodError"
    refute_includes result.to_s, "undefined method 'commands'"
  end

  def test_subagent_completed_with_applied_files_broadcasts_buffer_updated
    queue = @session.broadcaster.subscribe

    @session.event_bus.emit(
      Rubik::Events::SUBAGENT_COMPLETED,
      { id: "sub-apply", role: "dev", state: "completed", applied_files: ["lib/a.rb", " ", nil, "", "lib/b.rb"] }
    )
    @session.event_bus.emit(
      Rubik::Events::SUBAGENT_COMPLETED,
      { "id" => "sub-apply-str", "applied_files" => ["lib/c.rb"] }
    )

    events = drain_queue(queue, 4)
    assert_equal(
      ["subagent_completed", "buffer_updated", "subagent_completed", "buffer_updated"],
      events.map { |ev| ev[:event] }
    )

    assert_equal(
      { session_id: "sess_subagents", action: "auto_apply", reason: "subagent_auto_apply", applied: ["lib/a.rb", "lib/b.rb"] },
      events[1][:data]
    )
    assert_equal(
      { session_id: "sess_subagents", action: "auto_apply", reason: "subagent_auto_apply", applied: ["lib/c.rb"] },
      events[3][:data]
    )
  ensure
    @session.broadcaster.unsubscribe(queue) if queue
  end

  def test_subagent_completed_without_applied_files_skips_buffer_updated
    queue = @session.broadcaster.subscribe

    [
      { id: "sub-none", state: "completed" },
      { id: "sub-nil", state: "completed", applied_files: nil },
      { id: "sub-empty", state: "completed", applied_files: [] },
      { id: "sub-blank", state: "completed", applied_files: ["", "   ", nil] },
      { id: "sub-string", state: "completed", applied_files: "lib/a.rb" }
    ].each do |payload|
      @session.event_bus.emit(Rubik::Events::SUBAGENT_COMPLETED, payload)
    end

    events = drain_queue(queue, 6, timeout: 0.3)
    assert_equal(["subagent_completed"] * 5, events.map { |ev| ev[:event] })
  ensure
    @session.broadcaster.unsubscribe(queue) if queue
  end

  def test_subagent_completed_applied_files_redacts_secrets
    queue = @session.broadcaster.subscribe
    key_canary = "sk-secret1234567890abcdef1234567890"
    env_canary = "sk-anothersecret1234567890abcdef"
    hidden_canary = "sk-hidden1234567890abcdef1234567890"

    @session.event_bus.emit(
      Rubik::Events::SUBAGENT_COMPLETED,
      {
        id: "sub-redact",
        state: "completed",
        api_key: hidden_canary,
        applied_files: ["lib/ok.rb", "#{key_canary}.rb", "OPENAI_API_KEY=#{env_canary}"]
      }
    )

    events = drain_queue(queue, 2)
    assert_equal(["subagent_completed", "buffer_updated"], events.map { |ev| ev[:event] })

    events.each do |ev|
      json = JSON.generate(ev[:data])
      refute_includes json, key_canary
      refute_includes json, env_canary
      refute_includes json, hidden_canary
    end

    assert_equal ["lib/ok.rb", "***MASKED***.rb", "OPENAI_API_KEY=***MASKED***"], events[1][:data][:applied]

    get "/sessions/sess_subagents/subagents", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 200, last_response.status
    refute_includes last_response.body, key_canary
    refute_includes last_response.body, env_canary
    refute_includes last_response.body, hidden_canary
  ensure
    @session.broadcaster.unsubscribe(queue) if queue
  end
end
