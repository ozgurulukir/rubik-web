# frozen_string_literal: true

require "fileutils"
require "json"
require "tmpdir"
require_relative "test_helper"
require_relative "support/scripted_provider"

# Integration coverage for Pruner::Service binding, ShellFacade readers,
# deterministic history compaction, and disposal (#19).
class TestPrunerCompaction < Minitest::Test
  def setup
    @workspace_dir = Dir.mktmpdir("rubik-web-pruner-ws-")
    @home_dir = Dir.mktmpdir("rubik-web-pruner-home-")
    @snapshot_dir = Dir.mktmpdir("rubik-web-pruner-snap-")
    @storage_root = File.join(@home_dir, "rubikstorage")
    @sessions = []
  end

  def teardown
    @sessions.each(&:dispose!)
    [@workspace_dir, @home_dir, @snapshot_dir].each do |dir|
      FileUtils.rm_rf(dir) if dir && Dir.exist?(dir)
    end
  end

  def test_pruner_tool_visible_under_force_and_shell_facade_contract
    with_env("RUBIK_PRUNER_FORCE" => "1") do
      config = build_config("subagents.pruner.enabled" => true)
      session = build_session(config: config)

      assert_includes session.tool_registry.schemas.map { |s| s[:name] }, "prune_context"
      assert_same session.pruner_harness, session.context.get(Rubik::Coeffects::PRUNER)

      shell = session.shell
      assert_same session.llm_registry, shell.llm_registry
      assert_respond_to shell.llm_registry, :effective_input_limit_for
      spec = shell.current_model_spec
      assert_instance_of Hash, spec
      assert_equal config.model_spec("default")["provider"], spec["provider"]
      assert_equal config.model_spec("default")["name"], spec["name"]

      session.load_history!([{ role: "user", content: "Keep me" }])
      snapshot = shell.conversation_history
      assert_equal [{ role: "user", content: "Keep me" }], snapshot
      snapshot << { role: "assistant", content: "external mutation" }
      assert_equal 1, session.conversation_history.size

      status = session.tool_registry.get("prune_context").execute({ "action" => "status" })
      assert_ok status
      assert_includes status, "ceiling:"
      receipt = session.tool_registry.get("prune_context").execute({ "action" => "prune", "reason" => "test" })
      assert_ok receipt
      assert_match(/Prune queued|Prune declined/, receipt)
    end
  end

  def test_pruner_armor_hides_tool_when_not_forced
    session = build_session

    assert_nil session.pruner_harness
    assert_nil session.context.get(Rubik::Coeffects::PRUNER)
    refute_includes session.tool_registry.schemas.map { |s| s[:name] }, "prune_context"
  end

  def test_long_history_is_trimmed_without_altering_persisted_jsonl
    config = build_config
    session = build_session(config: config)
    session.run_turn("Initial turn")
    history = 60.times.map do |i|
      { role: i.even? ? "user" : "assistant", content: "Turn #{i}: durable transcript line" }
    end
    session.load_history!(history)
    transcript_path = session.recorder.session_file
    before_lines = File.readlines(transcript_path)

    session.run_turn("New question")

    assert_operator session.conversation_history.size, :<=, Rubik::Prompt::ContextCompactor::DEFAULT_MAX_CONVERSATION_ENTRIES
    assert_equal "New question", session.conversation_history.last(2).first[:content]
    assert_equal "OK", session.conversation_history.last[:content]

    after_lines = File.readlines(transcript_path)
    assert_equal before_lines.size + 2, after_lines.size
    assert_equal before_lines, after_lines.first(before_lines.size)
    assert_includes after_lines.last(2).join, "New question"
    assert_includes after_lines.last(2).join, "OK"
    refute_includes session.conversation_history.map { |row| row[:content] }.join, "Turn 0: durable transcript line"
  end

  def test_history_trims_to_model_ceiling_when_budget_is_small
    session = build_session
    session.llm_registry.define_singleton_method(:effective_input_limit_for) { |*_args| 400 }
    history = 10.times.map do |i|
      { role: i.even? ? "user" : "assistant", content: "Payload #{i} #{'x' * 380}" }
    end
    session.load_history!(history)

    session.run_turn("Short")

    window = session.conversation_history
    assert_operator window.size, :<, history.size
    assert_operator Rubik::Text::TokenEstimator.estimate_history(window), :<=, 400
    assert_equal "Short", window.last(2).first[:content]
  end

  def test_pruner_worker_and_listeners_shut_down_on_dispose
    with_env("RUBIK_PRUNER_FORCE" => "1") do
      session = build_session
      harness = session.pruner_harness
      worker = harness.instance_variable_get(:@worker)
      assert_predicate worker, :alive?

      session.dispose!

      assert_predicate harness, :stopped?
      refute_predicate worker, :alive?
      pruner_threads = Thread.list.select { |t| t.name == "rubik-pruner" && t.alive? }
      assert_empty pruner_threads
    end
  end

  def test_failing_pruner_plan_still_trims_history_to_ceiling
    session = build_session
    session.llm_registry.define_singleton_method(:effective_input_limit_for) { |*_args| 200 }
    failing_harness = Object.new
    failing_harness.define_singleton_method(:take_applicable_plan!) { |_window| raise "staged plan exploded" }
    session.define_singleton_method(:pruner_harness) { failing_harness }

    history = 20.times.map do |i|
      { role: i.even? ? "user" : "assistant", content: "Payload #{i} #{'x' * 30}" }
    end
    session.load_history!(history)

    assert_operator session.send(:compact_history_window!, apply_plan: true), :<, history.size
    window = session.conversation_history
    assert_operator Rubik::Text::TokenEstimator.estimate_history(window), :<=, 200
    assert_equal "Payload 19 #{'x' * 30}", window.last[:content]

    session.run_turn("Short")
    assert_equal "Short", session.conversation_history.last(2).first[:content]
  end

  def test_shell_facade_history_copy_is_deep
    session = build_session
    session.load_history!([{ role: "user", content: "Keep me" }])

    snapshot = session.shell.conversation_history
    snapshot[0][:content] << " mutated"
    snapshot[0][:content].replace("replaced")

    assert_equal "Keep me", session.conversation_history.first[:content]
  end

  private

  def assert_ok(output)
    refute(output.is_a?(Rubik::ToolOutput) && output.error?, output)
  end

  def with_env(vars)
    previous = vars.transform_values { |key| ENV.fetch(key, nil) }
    vars.each { |key, value| ENV[key] = value }
    yield
  ensure
    previous.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
  end

  def build_config(overrides = {})
    config = Rubik::Config.new(root_dir: @workspace_dir, home_dir: @home_dir)
    config.set("storage.root", @storage_root)
    overrides.each { |key, value| config.set(key, value) }
    config
  end

  def build_session(config: nil)
    session = Rubik::Web::Session.new(
      root_dir: @workspace_dir,
      config: config || build_config,
      snapshot_dir: @snapshot_dir,
      provider: ScriptedProvider.new(["OK"])
    )
    @sessions << session
    session
  end
end
