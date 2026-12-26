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
    deadline = Time.now + timeout
    while events.size < expected_count && Time.now < deadline
      ev = queue.pop(timeout: 0.05)
      events << ev if ev
    end
    events
  end

  def test_subagent_events_forward_to_sse_and_update_endpoint
    queue = @session.broadcaster.subscribe

    @session.event_bus.emit(Rubik::Events::SUBAGENT_COMPLETED, { subagent_id: "sub-1", summary: "Finished analysis" })
    @session.event_bus.emit(Rubik::Events::SUBAGENT_ERROR_PAUSED, { subagent_id: "sub-2", error: "Rate limit hit" })
    @session.event_bus.emit(Rubik::Events::SUBAGENT_MESSAGE_TO_PARENT, { subagent_id: "sub-3", message: "Found 2 issues" })
    @session.event_bus.emit(Rubik::Events::UNIT_STATE_CHANGED, { unit_id: "unit-4", state: "running" })

    events = drain_queue(queue, 4)
    assert_equal 4, events.size
    assert_equal(
      ["subagent_completed", "subagent_error_paused", "subagent_message_to_parent", "unit_state_changed"],
      events.map { |ev| ev[:event] }
    )

    get "/sessions/sess_subagents/subagents", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 200, last_response.status
    body = JSON.parse(last_response.body)
    assert_equal "sess_subagents", body["session_id"]
    assert_equal 4, body["subagents"].size
    assert_equal(["sub-1", "sub-2", "sub-3", "unit-4"], body["subagents"].map { |entry| entry["id"] })
    assert_equal(["completed", "error_paused", "message", "running"], body["subagents"].map { |entry| entry["status"] })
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

    shared_bus.emit(Rubik::Events::SUBAGENT_COMPLETED, { subagent_id: "before-dispose" })
    deadline = Time.now + 2.0
    sleep 0.01 while session.subagent_tracker.snapshot.empty? && Time.now < deadline
    assert_equal 1, session.subagent_tracker.snapshot.size

    session.dispose!

    shared_bus.emit(Rubik::Events::SUBAGENT_COMPLETED, { subagent_id: "after-dispose" })
    shared_bus.emit(Rubik::Events::SUBAGENT_ERROR_PAUSED, { subagent_id: "after-dispose-2" })
    shared_bus.emit(Rubik::Events::SUBAGENT_MESSAGE_TO_PARENT, { subagent_id: "after-dispose-3" })
    shared_bus.emit(Rubik::Events::UNIT_STATE_CHANGED, { unit_id: "after-dispose-4" })
    sleep 0.05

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
    assert_equal({}, @session.shell.commands)
  end

  def test_inspect_runtime_tool_succeeds_with_shell_facade
    tool = @session.tool_registry.get("inspect_runtime")
    refute_nil tool
    result = tool.execute({})
    refute_includes result.to_s, "NoMethodError"
    refute_includes result.to_s, "undefined method 'commands'"
  end
end
