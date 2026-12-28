# frozen_string_literal: true

require "json"
require "tmpdir"
require "fileutils"
require_relative "test_helper"
require_relative "support/scripted_provider"

# Integration coverage for asynchronous goal_mode execution (#20): worker-thread
# isolation, GOAL_STATE/GOAL_LEDGER coeffects, SSE progress, ledger tool
# visibility/revocation, cooperative cancellation, and clean disposal.
class TestGoalMode < Minitest::Test
  include Rack::Test::Methods

  SECRET = "sk-ant-api03-#{'A' * 30}".freeze

  def setup
    @tmpdir = Dir.mktmpdir("rubik-web-goal-test")
    @snapshot_dir = File.join(@tmpdir, ".snapshots")
    @provider = ScriptedProvider.new(["Goal achieved: all done"])
    @session_manager = Rubik::Web::SessionManager.new(
      default_root_dir: @tmpdir,
      provider: @provider,
      model: "scripted-model",
      snapshot_dir: @snapshot_dir
    )
    @session = @session_manager.create(id: "goal_session")
    @rack_app = Rubik::Web::App.build(session_manager: @session_manager, sse_keepalive_interval: 0.1).freeze.app
  end

  def teardown
    @session_manager&.dispose_all!
    FileUtils.rm_rf(@tmpdir) if @tmpdir && Dir.exist?(@tmpdir)
  end

  def app
    @rack_app
  end

  def test_start_goal_requires_csrf_and_rejects_blank_or_invalid_steps
    post "/sessions/goal_session/goals", JSON.generate(goal: "Ship it"), { "HTTP_HOST" => "127.0.0.1", "CONTENT_TYPE" => "application/json" }
    assert_equal 403, last_response.status

    token = fetch_csrf_token
    post_json("/sessions/goal_session/goals", { goal: "   " }, token)
    assert_equal 422, last_response.status

    post_json("/sessions/goal_session/goals", { goal: "Ship it", steps: 0 }, token)
    assert_equal 422, last_response.status

    post_json("/sessions/goal_session/goals", { goal: "Ship it", steps: "abc" }, token)
    assert_equal 422, last_response.status
    assert_empty @provider.calls
  end

  def test_async_goal_returns_202_immediately_and_runs_on_worker_thread
    entered = Queue.new
    release = Queue.new
    provider = ScriptedProvider.new([lambda { |_messages, _opts|
                                       entered.push(true)
                                       release.pop
                                       "Goal achieved"
                                     }])
    session = @session_manager.create(id: "goal_async", provider: provider)
    token = fetch_csrf_token
    queue = session.broadcaster.subscribe

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    post_json("/sessions/goal_async/goals", { goal: "Build feature" }, token)
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    assert_equal 202, last_response.status
    assert_equal "accepted", JSON.parse(last_response.body)["status"]
    assert_operator elapsed, :<, 0.5, "POST /goals blocked on the LLM call"
    assert_equal true, entered.pop(timeout: 3)
    assert_predicate session, :goal_active?
    assert_predicate session, :turn_active?
    assert_includes schema_names(session), "update_goal_ledger"

    release.push(true)
    wait_until(timeout: 5.0) { !session.turn_active? }
    refute_predicate session, :goal_active?
    refute_includes schema_names(session), "update_goal_ledger"

    events = drain_events(queue)
    names = events.map { |ev| ev[:event] }
    assert_includes names, "goal_started"
    assert_includes names, "goal_progress"
    assert_includes names, "goal_completed"
    assert_includes names, "goal_finished"
    assert_includes names, "turn_started"
    assert_includes names, "turn_completed"

    started_event = events.find { |ev| ev[:event] == "goal_started" }
    assert_equal "Build feature", started_event[:data][:goal]
    assert_equal true, started_event[:data][:ledger_enabled]
    completed = events.find { |ev| ev[:event] == "goal_completed" }
    assert_equal "completed", completed[:data][:status]
    assert_equal "Goal achieved", completed[:data][:output]
  ensure
    release&.push(true) if release && release.empty?
    session&.broadcaster&.unsubscribe(queue) if defined?(queue) && queue
  end

  def test_goal_state_budget_routing_and_sanitized_progress_events
    routed = []
    config = Rubik::Config.new(root_dir: @tmpdir, home_dir: @tmpdir)
    config.set("agent.goal_max_steps", 7)
    router = Object.new
    router.instance_variable_set(:@provider, @provider)
    router.instance_variable_set(:@config, config)
    router.define_singleton_method(:registry) { @registry ||= Rubik::LLM::Registry.new(@config) }
    router.define_singleton_method(:route) do |task_type:, prompt:|
      routed << { task_type: task_type, prompt: prompt }
      { provider: @provider, model: "goal-model", role: :advanced, context_limit: 16_384, max_output_tokens: 2_048 }
    end
    session = @session_manager.create(id: "goal_routed", config: config, llm_router: router, provider: nil)
    token = fetch_csrf_token
    queue = session.broadcaster.subscribe

    post_json("/sessions/goal_routed/goals", { goal: "Fix auth with api_key=#{SECRET}" }, token)
    assert_equal 202, last_response.status
    wait_until(timeout: 5.0) { !session.turn_active? }

    assert_equal [{ task_type: :goal, prompt: "Fix auth with api_key=#{SECRET}" }], routed
    events = drain_events(queue)
    progress = events.select { |ev| ev[:event] == "goal_progress" }
    refute_empty progress
    assert_equal 7, progress.first[:data][:max_steps]
    assert_equal 1, progress.first[:data][:steps]

    all_json = events.map { |ev| JSON.generate(ev[:data]) }.join("\n")
    refute_includes all_json, SECRET

    get "/sessions/goal_routed/goals", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 200, last_response.status
    body = JSON.parse(last_response.body)
    assert_equal false, body["active"]
    assert_equal false, body["ledger_enabled"]
  ensure
    session&.broadcaster&.unsubscribe(queue) if defined?(queue) && queue
  end

  def test_goal_uris_and_ledger_updates_work_during_active_goal_run
    session = nil
    patch = JSON.generate(
      rev: 0,
      ops: [{ op: "add", path: "/tasks/-", value: { id: "t1", title: "Implement", status: "todo" } }]
    )
    provider = ScriptedProvider.new([
                                      [
                                        Rubik::LLM::Chunk.new(
                                          tool_use_delta: {
                                            "index" => 0, "id" => "call_1",
                                            "tool" => "update_goal_ledger", "args" => { "patch" => patch }
                                          },
                                          done: false
                                        ),
                                        Rubik::LLM::Chunk.new(done: true)
                                      ],
                                      "Goal achieved"
                                    ])
    config = Rubik::Config.new(root_dir: @tmpdir, home_dir: @tmpdir)
    session = @session_manager.create(id: "goal_ledger", provider: provider, config: config)
    token = fetch_csrf_token
    queue = session.broadcaster.subscribe

    post_json("/sessions/goal_ledger/goals", { goal: "Track progress" }, token)
    assert_equal 202, last_response.status
    wait_until(timeout: 5.0) { provider.calls.size >= 1 }

    # The ledger tool is advertised while the goal run is active.
    assert_includes provider.calls.first[:opts][:tools].map { |t| t[:name] }, "update_goal_ledger"

    # Intercept the second LLM call to read goal URIs before terminal revocation.
    wait_until(timeout: 5.0) { !session.turn_active? }
    events = drain_events(queue)
    ledger_events = events.select { |ev| ev[:event] == "goal_ledger_updated" }
    refute_empty ledger_events
    assert_equal 1, ledger_events.last[:data][:rev]
    assert_includes events.map { |ev| ev[:event] }, "tool_result"
    tool_result = events.find { |ev| ev[:event] == "tool_result" && ev[:data][:tool] == "update_goal_ledger" }
    assert_includes tool_result[:data][:output], "goal_ledger_applied"

    # On terminal completion GOAL_LEDGER is revoked; GOAL_STATE remains for URI reads.
    assert_nil session.context.get(Rubik::Coeffects::GOAL_LEDGER)
    assert_instance_of Rubik::Orchestrator::GoalState, session.context.get(Rubik::Coeffects::GOAL_STATE)
    refute_includes schema_names(session), "update_goal_ledger"
    assert_equal "completed", session.context.get(Rubik::Coeffects::GOAL_STATE).status.to_s
  ensure
    session&.broadcaster&.unsubscribe(queue) if defined?(queue) && queue
  end

  def test_goal_state_and_ledger_uris_are_readable_during_active_run
    session = nil
    entered = Queue.new
    release = Queue.new
    observed = {}
    provider = ScriptedProvider.new([lambda { |_messages, _opts|
                                       entered.push(true)
                                       release.pop
                                       observed[:state] = session.tool_registry.get("read_file").execute({ "path" => "rubik://goal/state" }).to_s
                                       observed[:ledger] = session.tool_registry.get("read_file").execute({ "path" => "rubik://goal/ledger" }).to_s
                                       "Goal achieved"
                                     }])
    session = @session_manager.create(id: "goal_uris", provider: provider)
    token = fetch_csrf_token

    post_json("/sessions/goal_uris/goals", { goal: "Inspect goal URIs" }, token)
    assert_equal true, entered.pop(timeout: 3)
    assert_instance_of Rubik::Orchestrator::GoalState, session.context.get(Rubik::Coeffects::GOAL_STATE)
    assert_instance_of Rubik::Orchestrator::GoalLedger::Ledger, session.context.get(Rubik::Coeffects::GOAL_LEDGER)
    assert_includes schema_names(session), "update_goal_ledger"

    release.push(true)
    wait_until(timeout: 5.0) { !session.turn_active? }
    assert_includes observed[:state], '<goal_state status="running"'
    assert_includes observed[:state], "Inspect goal URIs"
    assert_includes observed[:ledger], "<goal_ledger"
    assert_nil session.context.get(Rubik::Coeffects::GOAL_LEDGER)
    refute_includes schema_names(session), "update_goal_ledger"
  ensure
    release&.push(true) if release && release.empty?
  end

  def test_cancel_stops_goal_cooperatively_and_cleans_up
    entered = Queue.new
    release = Queue.new
    provider = ScriptedProvider.new([lambda { |_messages, _opts|
                                       entered.push(true)
                                       release.pop
                                       "Should not complete"
                                     }, "Recovered"])
    session = @session_manager.create(id: "goal_cancel", provider: provider)
    token = fetch_csrf_token
    queue = session.broadcaster.subscribe

    post_json("/sessions/goal_cancel/goals", { goal: "Long goal" }, token)
    assert_equal true, entered.pop(timeout: 3)
    assert_includes schema_names(session), "update_goal_ledger"

    post_json("/sessions/goal_cancel/goals/cancel", {}, token)
    assert_equal 200, last_response.status
    assert_equal true, JSON.parse(last_response.body)["cancelled"]

    release.push(true)
    wait_until(timeout: 5.0) { !session.turn_active? }
    events = drain_events(queue)
    names = events.map { |ev| ev[:event] }
    assert_includes names, "goal_cancelled"
    assert_includes names, "turn_cancelled"
    refute_includes names, "goal_completed"
    assert_nil session.context.get(Rubik::Coeffects::GOAL_LEDGER)
    refute_includes schema_names(session), "update_goal_ledger"
    assert_equal "stopped", session.context.get(Rubik::Coeffects::GOAL_STATE).status.to_s

    worker = session.start_turn("regular follow-up")
    assert worker.join(5)
    assert_includes drain_events(queue).map { |ev| ev[:event] }, "turn_completed"
  ensure
    release&.push(true) if release && release.empty?
    session&.broadcaster&.unsubscribe(queue) if defined?(queue) && queue
  end

  def test_overlapping_goal_and_turn_starts_are_rejected_with_409
    entered = Queue.new
    release = Queue.new
    provider = ScriptedProvider.new([lambda { |_messages, _opts|
                                       entered.push(true)
                                       release.pop
                                       "Done"
                                     }])
    session = @session_manager.create(id: "goal_overlap", provider: provider)
    token = fetch_csrf_token

    post_json("/sessions/goal_overlap/goals", { goal: "First goal" }, token)
    assert_equal 202, last_response.status
    assert_equal true, entered.pop(timeout: 3)

    post_json("/sessions/goal_overlap/goals", { goal: "Second goal" }, token)
    assert_equal 409, last_response.status
    post_json("/sessions/goal_overlap/turns", { prompt: "Regular turn" }, token)
    assert_equal 409, last_response.status

    release.push(true)
    wait_until(timeout: 5.0) { !session.turn_active? }

    # Regular turn active -> goal start refused.
    blocked = Queue.new
    free = Queue.new
    provider2 = ScriptedProvider.new([lambda { |_messages, _opts|
                                        blocked.push(true)
                                        free.pop
                                        "Done"
                                      }])
    session2 = @session_manager.create(id: "goal_overlap2", provider: provider2)
    worker = session2.start_turn("regular turn")
    assert_equal true, blocked.pop(timeout: 3)
    assert_raises(Rubik::Web::Session::TurnInProgressError) { session2.start_goal("A goal") }
    free.push(true)
    assert worker.join(5)
  ensure
    release&.push(true) if release && release.empty?
    free&.push(true) if free && free.empty?
  end

  def test_goal_failure_finalizes_state_and_revokes_ledger
    provider = ScriptedProvider.new([->(_messages, _opts) { raise "provider exploded" }])
    session = @session_manager.create(id: "goal_failure", provider: provider)
    token = fetch_csrf_token
    queue = session.broadcaster.subscribe

    post_json("/sessions/goal_failure/goals", { goal: "Failing goal" }, token)
    wait_until(timeout: 5.0) { !session.turn_active? }
    events = drain_events(queue)
    names = events.map { |ev| ev[:event] }
    assert_includes names, "goal_failed"
    assert_includes names, "turn_error"
    assert_includes events.find { |ev| ev[:event] == "goal_failed" }[:data][:reason], "provider exploded"
    assert_equal "failed", session.context.get(Rubik::Coeffects::GOAL_STATE).status.to_s
    assert_nil session.context.get(Rubik::Coeffects::GOAL_LEDGER)
    refute_includes schema_names(session), "update_goal_ledger"
  ensure
    session&.broadcaster&.unsubscribe(queue) if defined?(queue) && queue
  end

  def test_disposal_during_active_goal_run_leaves_no_threads_or_coeffects
    entered = Queue.new
    release = Queue.new
    provider = ScriptedProvider.new([lambda { |_messages, _opts|
                                       entered.push(true)
                                       release.pop
                                       "Done"
                                     }])
    session = @session_manager.create(id: "goal_dispose", provider: provider)
    token = fetch_csrf_token

    post_json("/sessions/goal_dispose/goals", { goal: "Disposable goal" }, token)
    assert_equal true, entered.pop(timeout: 3)
    worker = session.instance_variable_get(:@worker_thread)
    refute_nil worker

    disposer = Thread.new { session.dispose! }
    sleep 0.05
    refute_predicate session.runtime_manager, :disposed?, "Runtime disposed before worker exited"
    release.push(true)
    assert disposer.join(5), "dispose! hung during active goal run"
    refute_predicate worker, :alive?
    assert_predicate session.runtime_manager, :disposed?
    refute_predicate session, :goal_active?
    assert_nil session.context.get(Rubik::Coeffects::GOAL_LEDGER)
  ensure
    release&.push(true) if release && release.empty?
    disposer&.join(3)
  end

  def test_goal_ledger_disabled_never_advertises_update_goal_ledger
    config = Rubik::Config.new(root_dir: @tmpdir, home_dir: @tmpdir)
    config.set("goal.ledger.enabled", false)
    entered = Queue.new
    release = Queue.new
    provider = ScriptedProvider.new([lambda { |_messages, _opts|
                                       entered.push(true)
                                       release.pop
                                       "Goal achieved"
                                     }])
    session = @session_manager.create(id: "goal_no_ledger", provider: provider, config: config)
    token = fetch_csrf_token
    queue = session.broadcaster.subscribe

    post_json("/sessions/goal_no_ledger/goals", { goal: "No ledger goal" }, token)
    assert_equal true, entered.pop(timeout: 3)
    assert_nil session.context.get(Rubik::Coeffects::GOAL_LEDGER)
    refute_includes schema_names(session), "update_goal_ledger"

    release.push(true)
    wait_until(timeout: 5.0) { !session.turn_active? }
    events = drain_events(queue)
    assert_equal false, events.find { |ev| ev[:event] == "goal_started" }[:data][:ledger_enabled]
    assert_instance_of Rubik::Orchestrator::GoalState, session.context.get(Rubik::Coeffects::GOAL_STATE)
  ensure
    release&.push(true) if release && release.empty?
    session&.broadcaster&.unsubscribe(queue) if defined?(queue) && queue
  end

  def test_index_renders_goal_mode_controls
    get "/", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 200, last_response.status
    assert_includes last_response.body, 'id="btn-goal-mode"'
    assert_includes last_response.body, 'id="goal-banner"'
    assert_includes last_response.body, 'id="btn-goal-cancel"'
  end

  private

  def post_json(path, body, token)
    post path, JSON.generate(body), {
      "HTTP_HOST" => "127.0.0.1",
      "CONTENT_TYPE" => "application/json",
      "HTTP_X_CSRF_TOKEN" => token
    }
  end

  def schema_names(session)
    session.tool_registry.schemas.map { |schema| schema[:name] }
  end

  def drain_events(queue)
    events = []
    loop do
      event = queue.pop(true)
      break if event == Rubik::Web::Broadcaster::CLOSE_SENTINEL

      events << event
    rescue ThreadError
      break
    end
    events
  end
end
