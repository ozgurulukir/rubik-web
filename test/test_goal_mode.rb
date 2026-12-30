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
    session.set_auto_apply_mode!("on_test")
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
    session.set_auto_apply_mode!("on_test")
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
