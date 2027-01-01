# frozen_string_literal: true

require "json"
require "tmpdir"
require "fileutils"
require "minitest/mock"
require_relative "test_helper"
require_relative "support/scripted_provider"

# Token accounting, setup-failure publication, terminal payload symmetry, and
# context-disposal handling for asynchronous goal runs.
class TestGoalAccounting < Minitest::Test
  include Rack::Test::Methods

  def setup
    @tmpdir = Dir.mktmpdir("rubik-web-goal-accounting")
    File.write(File.join(@tmpdir, "notes.txt"), "hello\n")
    @provider = ScriptedProvider.new(["Goal achieved"])
    @session_manager = Rubik::Web::SessionManager.new(
      default_root_dir: @tmpdir,
      provider: @provider,
      model: "scripted-model",
      snapshot_dir: File.join(@tmpdir, ".snapshots")
    )
    @session = @session_manager.create(id: "goal_accounting")
    @rack_app = Rubik::Web::App.build(session_manager: @session_manager, sse_keepalive_interval: 0.1).freeze.app
  end

  def teardown
    @session_manager&.dispose_all!
    FileUtils.rm_rf(@tmpdir) if @tmpdir && Dir.exist?(@tmpdir)
  end

  def app
    @rack_app
  end

  def test_goal_progress_reports_increasing_provider_usage_and_persists_totals
    provider = UsageStreamProvider.new([
                                         { text: "Reading", tool_call: { id: "tc_1", tool: "read_file", args: { path: "notes.txt" } },
                                           usage: { input_tokens: 100, output_tokens: 10 } },
                                         { text: "Goal achieved", usage: { input_tokens: 250, output_tokens: 40 } }
                                       ])
    session = @session_manager.create(id: "goal_usage", provider: provider)
    session.set_auto_apply_mode!("on_test")
    queue = session.broadcaster.subscribe
    token = fetch_csrf_token

    post_json("/sessions/goal_usage/goals", { goal: "Read notes", steps: 5 }, token)
    assert_equal 202, last_response.status
    wait_until(timeout: 5.0) { !session.turn_active? }

    events = drain_events(queue)
    progress = events.select { |ev| ev[:event] == "goal_progress" }
    usages = progress.map { |ev| ev[:data][:usage] }
    refute_empty usages
    assert(usages.all? { |u| u[:input].is_a?(Integer) && u[:output].is_a?(Integer) })
    assert_equal [0, 100, 350], usages.map { |u| u[:input] }.uniq.sort
    assert_equal [0, 10, 50], usages.map { |u| u[:output] }.uniq.sort
    assert_operator usages.last[:input], :>, usages.first[:input]

    completed = events.find { |ev| ev[:event] == "goal_completed" }
    assert_equal 2, completed[:data][:steps]
    assert_equal 5, completed[:data][:max_steps]
    assert_equal({ input: 350, output: 50 }, completed[:data][:usage])
    state = session.context.get(Rubik::Coeffects::GOAL_STATE)
    assert_equal "completed", state.status.to_s
    assert_equal({ input: 350, output: 50 }, state.snapshot[:tokens])
  ensure
    session&.broadcaster&.unsubscribe(queue) if defined?(queue) && queue
  end

  def test_failed_goal_persists_usage_and_publishes_progress_counts
    provider = UsageStreamProvider.new([
                                         { text: "Reading", tool_call: { id: "tc_1", tool: "read_file", args: { path: "notes.txt" } },
                                           usage: { input_tokens: 120, output_tokens: 15 } },
                                         :explode
                                       ])
    session = @session_manager.create(id: "goal_usage_fail", provider: provider)
    session.set_auto_apply_mode!("on_test")
    queue = session.broadcaster.subscribe
    token = fetch_csrf_token

    post_json("/sessions/goal_usage_fail/goals", { goal: "Fail after reading", steps: 8 }, token)
    assert_equal 202, last_response.status
    wait_until(timeout: 5.0) { !session.turn_active? }

    events = drain_events(queue)
    failed = events.find { |ev| ev[:event] == "goal_failed" }
    refute_nil failed
    assert_includes failed[:data][:reason], "provider exploded"
    assert_equal 2, failed[:data][:steps]
    assert_equal 8, failed[:data][:max_steps]
    assert_equal({ input: 120, output: 15 }, failed[:data][:usage])
    assert_includes events.map { |ev| ev[:event] }, "turn_error"

    state = session.context.get(Rubik::Coeffects::GOAL_STATE)
    assert_equal "failed", state.status.to_s
    assert_equal({ input: 120, output: 15 }, state.snapshot[:tokens])
  ensure
    session&.broadcaster&.unsubscribe(queue) if defined?(queue) && queue
  end

  def test_setup_failure_publishes_goal_failed_and_turn_error_without_stranding
    partial_state = Rubik::Orchestrator::GoalState.new(event_bus: nil)
    partial_state.define_singleton_method(:start!) { |*_start_args| raise "GoalState.start! exploded" }
    [
      ->(*_args, **_kwargs) { raise "GoalState.new exploded" },
      ->(*_args, **_kwargs) { partial_state }
    ].each_with_index do |stubbed_new, index|
      session = @session_manager.create(id: "goal_setup_#{index}")
      queue = session.broadcaster.subscribe
      token = fetch_csrf_token

      Rubik::Orchestrator::GoalState.stub(:new, stubbed_new) do
        post_json("/sessions/goal_setup_#{index}/goals", { goal: "Never starts", steps: 4 }, token)
        assert_equal 202, last_response.status
        wait_until(timeout: 5.0) { !session.turn_active? }
      end

      events = drain_events(queue)
      failed = events.find { |ev| ev[:event] == "goal_failed" }
      refute_nil failed, "Setup failure must publish goal_failed"
      assert_match(/GoalState\.(new|start!) exploded/, failed[:data][:reason])
      assert_equal 0, failed[:data][:steps]
      assert_equal 4, failed[:data][:max_steps]
      assert_equal({ input: 0, output: 0 }, failed[:data][:usage])
      assert_includes events.map { |ev| ev[:event] }, "turn_error"
      refute_includes events.map { |ev| ev[:event] }, "goal_completed"
      assert_nil session.instance_variable_get(:@active_goal_state)
    ensure
      session&.broadcaster&.unsubscribe(queue) if defined?(queue) && queue
    end
  end

  def test_cancelled_goal_payload_includes_steps_max_steps_and_usage
    entered = Queue.new
    release = Queue.new
    provider = UsageStreamProvider.new([
                                         { text: "Reading", tool_call: { id: "tc_1", tool: "read_file", args: { path: "notes.txt" } },
                                           usage: { input_tokens: 80, output_tokens: 12 } },
                                         lambda do
                                           entered.push(true)
                                           release.pop
                                           { text: "Too late", usage: { input_tokens: 900, output_tokens: 90 } }
                                         end
                                       ])
    session = @session_manager.create(id: "goal_usage_cancel", provider: provider)
    session.set_auto_apply_mode!("on_test")
    token = fetch_csrf_token
    queue = session.broadcaster.subscribe

    post_json("/sessions/goal_usage_cancel/goals", { goal: "Cancel me", steps: 6 }, token)
    assert_equal 202, last_response.status
    assert_equal true, entered.pop(timeout: 3)

    post_json("/sessions/goal_usage_cancel/goals/cancel", {}, token)
    assert_equal 200, last_response.status
    release.push(true)
    wait_until(timeout: 5.0) { !session.turn_active? }

    events = drain_events(queue)
    cancelled = events.find { |ev| ev[:event] == "goal_cancelled" }
    refute_nil cancelled
    assert_equal 2, cancelled[:data][:steps]
    assert_equal 6, cancelled[:data][:max_steps]
    assert_equal({ input: 80, output: 12 }, cancelled[:data][:usage])
    state = session.context.get(Rubik::Coeffects::GOAL_STATE)
    assert_equal "stopped", state.status.to_s
    assert_equal({ input: 80, output: 12 }, state.snapshot[:tokens])
  ensure
    release&.push(true) if release && release.empty?
    session&.broadcaster&.unsubscribe(queue) if defined?(queue) && queue
  end

  def test_disposed_supervisor_does_not_fabricate_active_subagent_stop
    original_get = Rubik::Coeffects.method(:get)
    Rubik::Coeffects.stub(:get, lambda { |ctx, key, *rest|
      raise Rubik::Runtime::ContextDisposedError, "context disposed" if key == Rubik::Coeffects::SUBAGENT_SUPERVISOR

      original_get.call(ctx, key, *rest)
    }) do
      session = @session_manager.create(id: "goal_disposed_supervisor", provider: ScriptedProvider.new(["Done"]))
      session.set_auto_apply_mode!("on_test")
      queue = session.broadcaster.subscribe
      worker = session.start_goal("Complete during teardown", steps: 3)
      assert worker.join(5)

      events = drain_events(queue)
      completed = events.find { |ev| ev[:event] == "goal_completed" }
      refute_nil completed
      assert_equal "completed", completed[:data][:status]
      assert_empty completed[:data][:reason].to_s
      assert_equal "completed", session.context.get(Rubik::Coeffects::GOAL_STATE).status.to_s
    ensure
      session&.broadcaster&.unsubscribe(queue) if defined?(queue) && queue
    end
  end

  def test_unreadable_supervisor_still_fails_conservative
    original_get = Rubik::Coeffects.method(:get)
    Rubik::Coeffects.stub(:get, lambda { |ctx, key, *rest|
      raise "supervisor unavailable" if key == Rubik::Coeffects::SUBAGENT_SUPERVISOR

      original_get.call(ctx, key, *rest)
    }) do
      session = @session_manager.create(id: "goal_broken_supervisor", provider: ScriptedProvider.new(["Done"]))
      session.set_auto_apply_mode!("on_test")
      queue = session.broadcaster.subscribe
      worker = session.start_goal("Check supervisor", steps: 3)
      assert worker.join(5)

      events = drain_events(queue)
      completed = events.find { |ev| ev[:event] == "goal_completed" }
      refute_nil completed
      assert_equal "stopped", completed[:data][:status]
      assert_includes completed[:data][:reason], "active subagent(s)"
    ensure
      session&.broadcaster&.unsubscribe(queue) if defined?(queue) && queue
    end
  end

  private

  def post_json(path, body, token)
    post path, JSON.generate(body), {
      "HTTP_HOST" => "127.0.0.1",
      "CONTENT_TYPE" => "application/json",
      "HTTP_X_CSRF_TOKEN" => token
    }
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

  # Streams scripted chunks with explicit token usage so BudgetManager's
  # cumulative totals flow through the real Loop#run / on_step contract.
  class UsageStreamProvider < Rubik::LLM::BaseProvider
    def initialize(steps)
      super()
      @steps = steps
      @calls = 0
      @mutex = Mutex.new
    end

    def stream_chat(_messages, _opts = {}, &block)
      entry = @mutex.synchronize { @steps[@calls].tap { @calls += 1 } }
      entry = entry.call if entry.respond_to?(:call)
      raise "provider exploded" if entry == :explode

      block.call(Rubik::LLM::Chunk.new(
                   text_delta: entry[:text], tool_use_delta: entry[:tool_call], usage: entry[:usage], done: false
                 ))
      block.call(Rubik::LLM::Chunk.new(usage: entry[:usage], done: true))
      Rubik::LLM::Response.new(text: entry[:text].to_s, usage: entry[:usage] || {}, streamed: true)
    end
  end
end
