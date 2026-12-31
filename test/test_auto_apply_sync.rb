# frozen_string_literal: true

require "json"
require "timeout"
require "tmpdir"
require "fileutils"
require_relative "test_helper"
require_relative "support/scripted_provider"

class TestAutoApplySync < Minitest::Test
  include Rack::Test::Methods

  def setup
    @workspace = Dir.mktmpdir("rubik-web-auto-apply-ws")
    @home_dir = Dir.mktmpdir("rubik-web-auto-apply-home")
    @snapshot_dir = Dir.mktmpdir("rubik-web-auto-apply-snap")
    @global_cfg = File.join(@home_dir, ".rubik", "config.yml")
    @project_cfg = File.join(@workspace, ".rubik", "config.yml")
    @file_path = File.join(@workspace, "hello.txt")
    File.write(@file_path, "original\n")
    @session_manager = Rubik::Web::SessionManager.new(default_root_dir: @workspace)
    @app_class = Rubik::Web::App.build(session_manager: @session_manager)
  end

  def teardown
    @session_manager.dispose_all!
    FileUtils.rm_rf(@workspace)
    FileUtils.rm_rf(@home_dir)
    FileUtils.rm_rf(@snapshot_dir)
  end

  def app
    @app_class
  end

  def write_yaml(path, content)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, content)
  end

  def create_session(id:, config:)
    @session_manager.create(
      id: id,
      root_dir: @workspace,
      snapshot_dir: @snapshot_dir,
      config: config,
      provider: ScriptedProvider.new(["Done"])
    )
  end

  def post_json(path, body = {})
    post path, JSON.generate(body), {
      "HTTP_HOST" => "127.0.0.1",
      "CONTENT_TYPE" => "application/json",
      "HTTP_X_CSRF_TOKEN" => fetch_csrf_token
    }
  end

  def run_turn_and_wait(session, prompt)
    queue = session.broadcaster.subscribe
    worker = session.start_turn(prompt)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5.0
    events = []
    loop do
      remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      flunk "Timed out waiting for turn '#{prompt}'" if remaining <= 0

      ev = queue.pop(timeout: remaining)
      events << ev if ev
      break if ev && ["turn_completed", "turn_error", "turn_cancelled"].include?(ev[:event])
    end
    worker.join(2.0)
    events
  ensure
    session.broadcaster.unsubscribe(queue) if queue
  end

  def with_trusted_workspace
    previous = ENV.fetch("RUBIK_TRUST_WORKSPACE", nil)
    ENV["RUBIK_TRUST_WORKSPACE"] = "1"
    yield
  ensure
    previous.nil? ? ENV.delete("RUBIK_TRUST_WORKSPACE") : ENV["RUBIK_TRUST_WORKSPACE"] = previous
  end

  def test_boot_overrides_disk_auto_apply_in_memory_without_touching_disk
    global_yaml = <<~YAML
      buffer:
        auto_apply: always
      subagents:
        auto_apply_buffer: true
    YAML
    project_yaml = <<~YAML
      buffer:
        auto_apply: always
    YAML
    write_yaml(@global_cfg, global_yaml)
    write_yaml(@project_cfg, project_yaml)

    session = with_trusted_workspace do
      config = Rubik::Config.new(root_dir: @workspace, home_dir: @home_dir)
      assert_equal "always", config.project_layer.dig("buffer", "auto_apply")
      create_session(id: "override-boot", config: config)
    end

    assert_equal "manual", session.auto_apply_mode
    assert_equal "manual", Rubik::Config.get(session.config, "buffer.auto_apply")
    assert_equal false, Rubik::Config.get(session.config, "subagents.auto_apply_buffer")
    assert_equal false, Rubik::Config.get(session.config, "buffer.model_can_apply")
    assert_equal false, Rubik::Orchestrator::AutoApply.apply?(session.config, trigger: :completion, subagent: true)
    assert_equal false, Rubik::Orchestrator::AutoApply.apply?(session.config, trigger: :finish)
    assert_equal false, Rubik::Orchestrator::AutoApply.apply?(session.config, trigger: :pre_execution, tool: "test")
    assert_equal false, Rubik::Orchestrator::AutoApply.apply?(session.config, trigger: :post_tool)
    assert_equal global_yaml, File.read(@global_cfg)
    assert_equal project_yaml, File.read(@project_cfg)
  end

  def test_ui_auto_apply_updates_loop_and_subagents_on_ladder_without_disk_writes
    global_yaml = "subagents:\n  auto_apply_buffer: true\n"
    write_yaml(@global_cfg, global_yaml)
    config = Rubik::Config.new(root_dir: @workspace, home_dir: @home_dir)
    session = create_session(id: "ui-sync", config: config)

    post_json("/sessions/ui-sync/buffer/auto_apply", { mode: "on_finish" })
    assert_equal 200, last_response.status
    assert_equal "on_finish", Rubik::Config.get(session.config, "buffer.auto_apply")
    assert_equal false, Rubik::Config.get(session.config, "subagents.auto_apply_buffer")
    assert_equal true, Rubik::Config.get(session.config, "buffer.model_can_apply")
    assert_equal true, Rubik::Orchestrator::AutoApply.apply?(session.config, trigger: :finish)
    assert_equal true, Rubik::Orchestrator::AutoApply.apply?(session.config, trigger: :completion, subagent: true)
    assert_equal false, Rubik::Orchestrator::AutoApply.apply?(session.config, trigger: :pre_execution, tool: "test")
    assert_equal false, Rubik::Orchestrator::AutoApply.apply?(session.config, trigger: :post_tool)

    post_json("/sessions/ui-sync/buffer/auto_apply", { mode: "on_test" })
    assert_equal 200, last_response.status
    assert_equal true, Rubik::Orchestrator::AutoApply.apply?(session.config, trigger: :pre_execution, tool: "test")
    assert_equal true, Rubik::Orchestrator::AutoApply.apply?(session.config, trigger: :finish)
    assert_equal true, Rubik::Orchestrator::AutoApply.apply?(session.config, trigger: :completion, subagent: true)
    assert_equal false, Rubik::Orchestrator::AutoApply.apply?(session.config, trigger: :post_tool)

    post_json("/sessions/ui-sync/buffer/auto_apply", { mode: "always" })
    assert_equal 200, last_response.status
    assert_equal "always", Rubik::Config.get(session.config, "buffer.auto_apply")
    assert_equal false, Rubik::Config.get(session.config, "subagents.auto_apply_buffer")
    assert_equal true, Rubik::Config.get(session.config, "buffer.model_can_apply")
    assert_equal true, Rubik::Orchestrator::AutoApply.apply?(session.config, trigger: :post_tool)
    assert_equal true, Rubik::Orchestrator::AutoApply.apply?(session.config, trigger: :completion, subagent: true)

    post_json("/sessions/ui-sync/buffer/auto_apply", { mode: "manual" })
    assert_equal 200, last_response.status
    assert_equal false, Rubik::Config.get(session.config, "buffer.model_can_apply")
    assert_equal false, Rubik::Orchestrator::AutoApply.apply?(session.config, trigger: :finish)
    assert_equal false, Rubik::Orchestrator::AutoApply.apply?(session.config, trigger: :completion, subagent: true)
    assert_equal global_yaml, File.read(@global_cfg)
    refute File.exist?(@project_cfg)
  end

  def test_explicit_user_model_can_apply_false_is_never_escalated
    global_yaml = <<~YAML
      buffer:
        model_can_apply: false
    YAML
    write_yaml(@global_cfg, global_yaml)
    config = Rubik::Config.new(root_dir: @workspace, home_dir: @home_dir)
    session = create_session(id: "forbid-apply", config: config)

    assert_equal false, Rubik::Config.get(session.config, "buffer.model_can_apply")
    post_json("/sessions/forbid-apply/buffer/auto_apply", { mode: "always" })
    assert_equal 200, last_response.status
    assert_equal "always", Rubik::Config.get(session.config, "buffer.auto_apply")
    assert_equal false, Rubik::Config.get(session.config, "subagents.auto_apply_buffer")
    assert_equal false, Rubik::Config.get(session.config, "buffer.model_can_apply")
    assert_equal false, Rubik::Orchestrator::AutoApply.apply?(session.config, trigger: :finish)
    assert_equal false, Rubik::Orchestrator::AutoApply.apply?(session.config, trigger: :completion, subagent: true)
    assert_equal false, Rubik::Orchestrator::AutoApply.apply?(session.config, trigger: :post_tool)
    assert_equal false, session.auto_apply_allowed?(:finish)
    assert_equal global_yaml, File.read(@global_cfg)
  end

  def test_operator_apply_and_http_apply_succeed_in_manual_mode
    config = Rubik::Config.new(root_dir: @workspace, home_dir: @home_dir)
    session = create_session(id: "manual-apply", config: config)
    assert_equal false, Rubik::Config.get(session.config, "buffer.model_can_apply")

    session.buffer_manager.write("hello.txt", "via bang\n")
    events = run_turn_and_wait(session, "!apply")
    completed = events.find { |ev| ev[:event] == "turn_completed" }
    refute_nil completed
    assert_includes completed[:data][:output], "Applied 1 file(s): hello.txt"
    assert_equal "via bang\n", File.read(@file_path)

    session.buffer_manager.write("hello.txt", "via http\n")
    post_json("/sessions/manual-apply/buffer/apply", { paths: ["hello.txt"] })
    assert_equal 200, last_response.status
    assert_equal ["hello.txt"], JSON.parse(last_response.body)["applied"]
    assert_equal "via http\n", File.read(@file_path)
  end

  def test_allow_cmd_with_project_scope_works_without_scoped_error
    with_trusted_workspace do
      config = Rubik::Config.new(root_dir: @workspace, home_dir: @home_dir)
      session = create_session(id: "allow-cmd-proj", config: config)

      events = run_turn_and_wait(session, '!allow-cmd add "echo rubik-ok" --project')
      completed = events.find { |ev| ev[:event] == "turn_completed" }
      refute_nil completed
      assert_includes completed[:data][:output], "Added command prefix: echo rubik-ok"
      refute_includes completed[:data][:output], "Scoped child configurations cannot persist to disk"
      assert session.config.respond_to?(:global_layer)
      assert session.config.respond_to?(:project_layer)
      assert_includes File.read(@project_cfg), "echo rubik-ok"
    end
  end

  def test_stub_config_without_set_does_not_crash
    stub_config = Object.new
    stub_config.define_singleton_method(:event_bus=) { |_eb| nil }
    stub_config.define_singleton_method(:fetch) do |key, default = nil|
      case key
      when "buffer.auto_apply" then "always"
      when "subagents.auto_apply_buffer" then true
      else default
      end
    end
    session = create_session(id: "stub-cfg", config: stub_config)

    assert_equal "manual", session.auto_apply_mode
    assert_equal "on_finish", session.set_auto_apply_mode!("on_finish")
    assert_equal "on_finish", session.auto_apply_mode
  end

  def test_on_change_listener_reading_session_state_does_not_deadlock
    config = Rubik::Config.new(root_dir: @workspace, home_dir: @home_dir)
    session = create_session(id: "no-deadlock", config: config)
    observed = []

    config.on_change("buffer") do |key, value, _old|
      observed << [key, value, session.disposed?, session.auto_apply_mode]
      probe = Thread.new { [session.disposed?, session.auto_apply_mode] }
      observed << probe.value
    end

    Timeout.timeout(2) do
      assert_equal "always", session.set_auto_apply_mode!("always")
    end

    refute_empty observed
    assert_equal "always", session.auto_apply_mode
  end

  def test_sync_auto_apply_rolls_back_on_partial_set_failure
    config = Rubik::Config.new(root_dir: @workspace, home_dir: @home_dir)
    session = create_session(id: "atomic-rollback", config: config)
    assert_equal "always", session.set_auto_apply_mode!("always")

    orig_set = config.method(:set)
    calls = 0
    config.define_singleton_method(:set) do |key, value, persist: nil|
      calls += 1
      raise "boom on third write" if calls == 3

      orig_set.call(key, value, persist: persist)
    end

    err = assert_raises(RuntimeError) { session.set_auto_apply_mode!("manual") }
    assert_equal "boom on third write", err.message
    assert_equal "always", session.auto_apply_mode
    assert_equal true, Rubik::Config.get(config, "buffer.model_can_apply")
    assert_equal false, Rubik::Config.get(config, "subagents.auto_apply_buffer")
    assert_equal "always", Rubik::Config.get(config, "buffer.auto_apply")
  end

  def test_shared_config_does_not_latch_forbid_model_apply_across_sessions
    shared_config = Rubik::Config.new(root_dir: @workspace, home_dir: @home_dir)
    session1 = create_session(id: "shared-1", config: shared_config)
    assert_equal false, Rubik::Config.get(session1.config, "buffer.model_can_apply")

    session2 = create_session(id: "shared-2", config: shared_config)
    assert_equal "always", session2.set_auto_apply_mode!("always")
    assert_equal true, Rubik::Config.get(session2.config, "buffer.model_can_apply")
    assert_equal "always", Rubik::Config.get(session2.config, "buffer.auto_apply")
  end

  def test_shared_config_always_session_does_not_silence_manual_session_goal_warnings
    shared_config = Rubik::Config.new(root_dir: @workspace, home_dir: @home_dir)
    manual_session = create_session(id: "shared-manual", config: shared_config)
    always_session = create_session(id: "shared-always", config: shared_config)
    assert_equal "always", always_session.set_auto_apply_mode!("always")
    assert_equal "manual", manual_session.auto_apply_mode
    assert_equal true, Rubik::Config.get(shared_config, "buffer.model_can_apply")
    assert_equal false, manual_session.model_can_apply?
    assert_equal false, manual_session.goal_apply_contract[:model_can_apply]

    manual_session.buffer_manager.write("staged.txt", "staged\n")
    queue = manual_session.broadcaster.subscribe
    worker = manual_session.start_goal("Ship staged edits")
    assert worker.join(5)
    events = []
    events << queue.pop until queue.empty?

    started = events.find { |ev| ev[:event] == "goal_started" }
    refute_nil started
    assert_equal false, started[:data][:model_can_apply]
    assert_equal true, started[:data][:staged_only]
    assert_equal Rubik::Web::PartialPresenters::GOAL_MODE_MANUAL_TITLE, started[:data][:warning]
    completed = events.find { |ev| ev[:event] == "goal_completed" }
    refute_nil completed
    assert_equal Rubik::Buffer::ApplyContract.unapplied_goal_warning(["staged.txt"]), completed[:data][:warning]
    refute File.exist?(File.join(@workspace, "staged.txt")), "Manual session must not flush staged edits to disk"
  ensure
    manual_session&.broadcaster&.unsubscribe(queue) if defined?(queue) && queue
  end
end
