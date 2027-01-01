# frozen_string_literal: true

require "fileutils"
require "tmpdir"
require "minitest/mock"
require_relative "test_helper"
require_relative "support/scripted_provider"

# Integration coverage for session-scoped coeffects wired in SessionBoot:
# DMESG, TASK_MANAGER, IndexService/ASTService, Skills::Manager, and the
# opt-in LSP/MCP managers.
class TestSessionBootCoeffects < Minitest::Test
  COEFFECT_TOOLS = [
    "dmesg", "manage_task", "list_files", "search_symbols",
    "get_outline", "find_references", "get_symbol", "skill"
  ].freeze

  class FakeMCPClient
    attr_reader :tools, :calls, :stopped

    def initialize(tools)
      @tools = tools
      @calls = []
      @stopped = false
    end

    def start!(**)
      self
    end

    def list_tools(**)
      @tools
    end

    def running?
      !@stopped
    end

    def stop
      @stopped = true
    end

    def call_tool(name, args = {})
      @calls << { name: name, args: args }
      { "text" => "mcp ok" }
    end
  end

  def setup
    @workspace_dir = Dir.mktmpdir("rubik-web-coeffects-ws-")
    @home_dir = Dir.mktmpdir("rubik-web-coeffects-home-")
    @snapshot_dir = Dir.mktmpdir("rubik-web-coeffects-snap-")
    @extra_dirs = []
    @sessions = []
    FileUtils.mkdir_p(File.join(@workspace_dir, ".rubik"))
  end

  def teardown
    @sessions.each(&:dispose!)
    ([@workspace_dir, @home_dir, @snapshot_dir] + @extra_dirs).each do |dir|
      FileUtils.rm_rf(dir) if dir && Dir.exist?(dir)
    end
  end

  def test_coeffect_gated_tools_are_visible_and_share_session_services
    session = build_session
    names = schema_names(session)

    COEFFECT_TOOLS.each { |tool_name| assert_includes names, tool_name }
    assert_same session.dmesg, session.context.get(Rubik::Coeffects::DMESG)
    assert_same session.task_manager, session.context.get(Rubik::Coeffects::TASK_MANAGER)
    assert_same session.context_index, session.context.get(Rubik::Coeffects::CONTEXT_INDEX)
    assert_same session.ast_graph, session.context.get(Rubik::Coeffects::AST_GRAPH)
    assert_same session.skill_manager, session.context.get(Rubik::Coeffects::SKILL_MANAGER)
    assert_same session.task_manager, session.tool_registry.get("run_command").task_manager
    assert_same session.task_manager, session.tool_registry.get("manage_task").task_manager
    assert_same session.dmesg, session.tool_registry.get("dmesg").dmesg
  end

  def test_run_command_background_round_trips_through_manage_task
    session = build_session
    run_tool = session.tool_registry.get("run_command")
    manage_tool = session.tool_registry.get("manage_task")

    result = run_tool.execute({ "command" => "sleep 2", "background" => true })
    assert_equal :ok, result.status
    task_id = result.metadata["task_id"]
    refute_nil task_id
    assert_same session.task_manager.get(task_id), session.task_manager[task_id]

    status = manage_tool.execute({ "action" => "status", "task_id" => task_id })
    assert_includes status, task_id
    assert_includes status, "RUNNING"

    listed = manage_tool.execute({ "action" => "list" })
    assert_includes listed, task_id

    manage_tool.execute({ "action" => "kill", "task_id" => task_id })
    assert_equal :killed, session.task_manager.get(task_id).status
  end

  def test_tasks_and_dmesg_are_isolated_per_session_and_disposed_cleanly
    other_dir = Dir.mktmpdir("rubik-web-coeffects-other-")
    @extra_dirs << other_dir
    session_a = build_session
    session_b = build_session(root_dir: other_dir)

    refute_same session_a.dmesg, session_b.dmesg
    refute_same session_a.task_manager, session_b.task_manager

    task_a = session_a.task_manager.start("sleep 10")
    task_b = session_b.task_manager.start("sleep 10")
    session_a.dmesg.log(:test, :warn, "api_key=secret-a-1234567890")
    session_b.dmesg.log(:test, :info, "only in b")

    leaked = session_b.dmesg.tail.count { |r| r.message.include?("secret-a") }
    assert_equal 0, leaked
    refute_same task_a, session_b.task_manager.get(task_a.id)
    refute_equal task_a.pid, task_b.pid

    session_a.dispose!
    assert_equal :killed, task_a.status
    refute_includes Rubik::Runtime::TaskRegistry.to_a, session_a.task_manager
    assert_equal :running, task_b.status
    assert_same task_b, session_b.task_manager.get(task_b.id)
  end

  def test_skills_discovery_invocation_prompt_and_epoch_teardown
    skill_dir = File.join(@home_dir, ".rubik", "skills", "demo-skill")
    FileUtils.mkdir_p(skill_dir)
    File.write(File.join(skill_dir, "SKILL.md"), "---\nname: demo-skill\ndescription: A demo skill\n---\n\nHello from demo skill.\n")

    provider = ScriptedProvider.new(["done"])
    session = build_session(provider: provider)

    assert_includes schema_names(session), "skill"
    skill_names = session.skill_manager.prompt_index.map { |s| s[:name] }
    assert_equal ["demo-skill"], skill_names
    assert_predicate session.skill_manager, :epoch_open?

    output = session.tool_registry.get("skill").execute({ "name" => "demo-skill" })
    assert_includes output, "Hello from demo skill."

    worker = session.start_turn("say hi")
    assert worker.join(5), "skill turn did not finish"
    system_prompt = provider.calls.first[:messages].first[:content].to_s
    assert_includes system_prompt, "demo-skill"

    registry = session.tool_registry
    session.dispose!
    refute_predicate session.skill_manager, :epoch_open?
    assert_nil registry.get("skill")
  end

  def test_unconfigured_sessions_are_dormant_for_lsp_and_mcp
    session = build_session

    assert_nil session.lsp_manager
    assert_nil session.mcp_manager
    assert_nil session.context.get(Rubik::Coeffects::LSP_MANAGER)
    assert_nil session.context.get(Rubik::Coeffects::MCP_MANAGER)
    refute session.context.satisfied?([Rubik::Coeffects::LSP_MANAGER])
    refute session.context.satisfied?([Rubik::Coeffects::MCP_MANAGER])
  end

  def test_lsp_opt_in_provides_manager_and_stops_on_dispose
    lsp_double = Struct.new(:stopped) do
      def stop_all
        self.stopped = true
      end
    end.new(false)

    Rubik::LSP::Manager.stub(:new, ->(**) { lsp_double }) do
      session = build_session(config: build_config("lsp.enabled" => true))
      assert_same lsp_double, session.lsp_manager
      assert_same lsp_double, session.shell.lsp_manager
      assert_same lsp_double, session.context.get(Rubik::Coeffects::LSP_MANAGER)
      session.dispose!
    end
    assert lsp_double.stopped
  end

  def test_scoped_parent_config_exposes_layer_fallback_for_lsp_opt_in
    scoped_parent = build_config.extend("lsp.enabled" => true)
    wrapped = Rubik::Web::SessionConfig.new(scoped_parent)

    assert_equal({ "lsp" => { "enabled" => true } }, wrapped.project_layer)
    assert_equal({ "lsp" => { "enabled" => true } }, wrapped.global_layer)

    lsp_double = Struct.new(:stopped) do
      def stop_all
        self.stopped = true
      end
    end.new(false)

    Rubik::LSP::Manager.stub(:new, ->(**) { lsp_double }) do
      session = build_session(config: scoped_parent)
      assert_same lsp_double, session.lsp_manager
      session.dispose!
    end
    assert lsp_double.stopped
  end

  def test_mcp_opt_in_registers_proxy_tools_shares_guard_and_stops_on_dispose
    tool_def = {
      "name" => "echo_tool",
      "description" => "Echoes text",
      "inputSchema" => { "type" => "object", "properties" => { "text" => { "type" => "string" } } }
    }
    client = FakeMCPClient.new([tool_def])
    config = build_config("mcp.servers" => { "demo" => { "command" => "true", "args" => [] } })

    Rubik::MCP::Client.stub(:new, ->(*) { client }) do
      session = build_session(config: config)
      assert_instance_of Rubik::MCP::Manager, session.mcp_manager
      assert_same session.guard, session.mcp_manager.guard
      assert_same session.mcp_manager, session.context.get(Rubik::Coeffects::MCP_MANAGER)
      assert_same session.tool_registry, session.mcp_manager.tools_registry
      assert_includes schema_names(session), "mcp_demo_echo_tool"

      proxy = session.tool_registry.get("mcp_demo_echo_tool")
      assert_equal "mcp ok", proxy.execute({ "text" => "hi" }).output
      assert_equal [{ name: "echo_tool", args: { "text" => "hi" } }], client.calls

      session.dispose!
      assert_predicate client, :stopped
    end
  end

  def test_huge_root_skips_boot_scan_unless_opted_in
    File.write(File.join(@workspace_dir, "alpha.rb"), "def alpha\n  1\nend\n")
    home_config = Rubik::Config.new(root_dir: @workspace_dir, home_dir: @workspace_dir)

    skipped = build_session(config: home_config)
    assert_empty skipped.context_index.files

    home_config.set("context.boot_scan_on_huge_root", true)
    scanned = build_session(config: home_config)
    assert_includes scanned.context_index.files.keys, "alpha.rb"
  end

  def test_warmup_indexes_files_and_purges_stale_ast_entries
    File.write(File.join(@workspace_dir, "alpha.rb"), "def alpha_greeting\n  'hello'\nend\n")
    stale_path = File.join(@workspace_dir, "ghost.rb")
    cache_store = Rubik::AST::CacheStore.new(root_dir: @workspace_dir, home_dir: @home_dir)
    graph = Rubik::AST::Graph.new
    graph.index_file(stale_path, "def ghost\nend\n")
    graph.save_to_cache(cache_store)

    session = build_session
    assert_includes session.context_index.files.keys, "alpha.rb"
    assert_includes session.ast_graph.indexed_paths, File.join(@workspace_dir, "alpha.rb")
    refute_includes session.ast_graph.indexed_paths, stale_path
  end

  def test_async_warmup_does_not_block_session_creation_and_stops_on_dispose
    File.write(File.join(@workspace_dir, "beta.rb"), "def beta\n  2\nend\n")
    config = build_config("ast.async_warm" => true)

    Rubik::Runtime::IndexService.stub(:sync_roots, ->(*) { sleep 0.4 }) do
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      session = build_session(config: config)
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
      assert_operator elapsed, :<, 0.3, "Session creation blocked on AST warm-up"

      warm_thread = session.warmup.thread
      refute_nil warm_thread
      session.dispose!
      refute_predicate warm_thread, :alive?
    end
  end

  def test_dispose_warns_when_warmup_thread_outlives_join_timeout
    config = build_config("ast.async_warm" => true)
    entered = Queue.new
    release = Queue.new
    captured = []
    warm_thread = nil

    slow_sync = lambda do |*|
      entered << true
      release.pop
    end

    Rubik::Runtime::IndexService.stub(:sync_roots, slow_sync) do
      session = build_session(config: config)
      warm_thread = session.warmup.thread
      refute_nil warm_thread
      assert_equal true, entered.pop(timeout: 2)

      stub_const_value(Rubik::Web::WorkspaceWarmup, :JOIN_TIMEOUT, 0.1) do
        Rubik::Log.stub(:warn, ->(_subsystem, message) { captured << message }) do
          session.dispose!
        end
      end

      # Disposal proceeded despite the leaked warmup thread (warn-and-proceed,
      # mirroring the turn-worker path); no unbounded join was introduced.
      assert_predicate warm_thread, :alive?
      assert_predicate session.runtime_manager, :disposed?
      assert_equal 1, captured.size
      assert_includes captured[0], "[WorkspaceWarmup]"
      assert_includes captured[0], "did not stop within 0.1s dispose timeout"
      assert_includes captured[0], "rubik-web-ast-warmup"
    end
  ensure
    release << true
    warm_thread&.join(5)
  end

  private

  # Temporarily rebinds a constant, restoring the original afterwards.
  # Minitest's Object#stub covers methods, not constants.
  def stub_const_value(owner, name, value)
    original = owner.const_get(name)
    owner.send(:remove_const, name)
    owner.const_set(name, value)
    yield
  ensure
    owner.send(:remove_const, name) if owner.const_defined?(name, false)
    owner.const_set(name, original)
  end

  def build_config(overrides = {})
    config = Rubik::Config.new(root_dir: @workspace_dir, home_dir: @home_dir)
    overrides.each { |key, value| config.set(key, value) }
    config
  end

  def build_session(root_dir: @workspace_dir, config: nil, provider: nil)
    session = Rubik::Web::Session.new(
      root_dir: root_dir,
      config: config || build_config,
      snapshot_dir: @snapshot_dir,
      provider: provider || ScriptedProvider.new(["ok"])
    )
    @sessions << session
    session
  end

  def schema_names(session)
    session.tool_registry.schemas.map { |schema| schema[:name] }
  end
end
