# frozen_string_literal: true

require "json"
require "tmpdir"
require "fileutils"
require_relative "test_helper"
require_relative "support/scripted_provider"

# Goal run lifecycle: cooperative cancellation, overlap rejection, and disposal.
class TestGoalLifecycle < Minitest::Test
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

  def test_cancel_stops_goal_cooperatively_and_cleans_up
    entered = Queue.new
    release = Queue.new
    provider = ScriptedProvider.new([lambda { |_messages, _opts|
                                       entered.push(true)
                                       release.pop
                                       "Should not complete"
                                     }, "Recovered"])
    session = @session_manager.create(id: "goal_cancel", provider: provider)
    session.set_auto_apply_mode!("on_test")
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
    session.set_auto_apply_mode!("on_test")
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
    session2.set_auto_apply_mode!("on_test")
    worker = session2.start_turn("regular turn")
    assert_equal true, blocked.pop(timeout: 3)
    assert_raises(Rubik::Web::Session::TurnInProgressError) { session2.start_goal("A goal") }
    free.push(true)
    assert worker.join(5)
  ensure
    release&.push(true) if release && release.empty?
    free&.push(true) if free && free.empty?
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
    session.set_auto_apply_mode!("on_test")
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
