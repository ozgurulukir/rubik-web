# frozen_string_literal: true

require "json"
require "tmpdir"
require "fileutils"
require_relative "test_helper"
require_relative "support/scripted_provider"

# Goal ledger visibility, URI reads, and revocation on failure/completion.
class TestGoalLedger < Minitest::Test
  include Rack::Test::Methods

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
    session.set_auto_apply_mode!("on_test")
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
    session.set_auto_apply_mode!("on_test")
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

  def test_goal_failure_finalizes_state_and_revokes_ledger
    provider = ScriptedProvider.new([->(_messages, _opts) { raise "provider exploded" }])
    session = @session_manager.create(id: "goal_failure", provider: provider)
    session.set_auto_apply_mode!("on_test")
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
    session.set_auto_apply_mode!("on_test")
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
