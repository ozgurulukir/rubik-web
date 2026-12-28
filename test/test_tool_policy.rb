# frozen_string_literal: true

require "fileutils"
require "tmpdir"
require_relative "test_helper"
require_relative "support/scripted_provider"

class TestToolPolicy < Minitest::Test
  include Rack::Test::Methods

  LSP_TOOLS = ["lsp_diagnostics", "lsp_hover", "lsp_definition", "lsp_references"].freeze

  def setup
    @workspace_dir = Dir.mktmpdir("rubik-web-policy-")
    @snapshot_dir = Dir.mktmpdir("rubik-web-policy-snapshots-")
    @sessions = []
  end

  def teardown
    @sessions.each(&:dispose!)
    FileUtils.rm_rf(@workspace_dir) if @workspace_dir && Dir.exist?(@workspace_dir)
    FileUtils.rm_rf(@snapshot_dir) if @snapshot_dir && Dir.exist?(@snapshot_dir)
  end

  def app
    @rack_app
  end

  def test_default_session_omits_disabled_tools_from_schemas
    session = build_session

    names = schema_names(session)
    Rubik::Web::ToolPolicy::DISABLED_TOOLS.each do |tool_name|
      refute_includes names, tool_name, "#{tool_name} must not be advertised to the LLM"
    end
    assert_includes names, "read_file"
    assert_includes names, "write_file"
    assert_includes names, "run_command"
    ["dmesg", "manage_task", "list_files", "search_symbols", "get_outline", "find_references", "get_symbol", "skill",
     "storage", "show_file"].each do |tool_name|
      assert_includes names, tool_name, "#{tool_name} should be visible with session coeffects wired"
    end
    assert_equal 29, names.size
  end

  def test_disabled_tool_aliases_are_unregistered
    session = build_session
    aliases = session.tool_registry.aliases_map.keys

    ["create_tool", "add_tool", "create_command", "add_command", "delete_tool",
     "register_service", "repair_runtime", "repl"].each do |tool_alias|
      assert_nil session.tool_registry.get(tool_alias), "alias #{tool_alias} must not resolve"
      refute_includes aliases, tool_alias
    end
  end

  def test_direct_get_returns_fail_closed_stub_with_actionable_error
    session = build_session

    Rubik::Web::ToolPolicy::DISABLED_TOOLS.each do |tool_name|
      stub = session.tool_registry.get(tool_name)
      assert_instance_of Rubik::Web::ToolPolicy::PolicyStub, stub

      error = assert_raises(Rubik::Web::ToolPolicy::PolicyError) { stub.execute({}) }
      assert_includes error.message, tool_name
      assert_includes error.message, "--allow-unsafe-tools"
      assert_includes error.message, "browser requests cannot change this policy"
    end
  end

  def test_policy_stub_is_hidden_by_unsatisfied_coeffect
    session = build_session

    assert_equal [Rubik::Web::ToolPolicy::UNSATISFIED_COEFFECT], Rubik::Web::ToolPolicy::PolicyStub.requires
    refute session.context.satisfied?(Rubik::Web::ToolPolicy::PolicyStub::REQUIRES)
    refute_includes schema_names(session), "synthesize_tool"
  end

  def test_session_opt_in_exposes_disabled_tools
    session = build_session(allow_unsafe_tools: true)
    names = schema_names(session)

    Rubik::Web::ToolPolicy::DISABLED_TOOLS.each do |tool_name|
      assert_includes names, tool_name
      refute_instance_of Rubik::Web::ToolPolicy::PolicyStub, session.tool_registry.get(tool_name)
    end
  end

  def test_non_boolean_opt_in_values_fail_closed
    session = build_session(allow_unsafe_tools: "true")

    refute_includes schema_names(session), "synthesize_tool"
    assert_instance_of Rubik::Web::ToolPolicy::PolicyStub, session.tool_registry.get("synthesize_tool")
  end

  def test_apply_is_idempotent
    registry = build_session.tool_registry
    before = registry.list.map(&:name).sort

    Rubik::Web::ToolPolicy.apply!(registry)
    Rubik::Web::ToolPolicy.apply!(registry)

    assert_equal before, registry.list.map(&:name).sort
    assert_instance_of Rubik::Web::ToolPolicy::PolicyStub, registry.get("synthesize_tool")
    refute_includes schema_names_from(registry), "synthesize_tool"
  end

  def test_server_option_propagates_through_session_manager
    default_server = Rubik::Web::Server.new(root: @workspace_dir)
    @sessions << default_server.session_manager.default_session
    refute default_server.allow_unsafe_tools
    refute_includes schema_names(@sessions.last), "synthesize_tool"

    opted_in_server = Rubik::Web::Server.new(root: @workspace_dir, allow_unsafe_tools: true)
    @sessions << opted_in_server.session_manager.default_session
    assert opted_in_server.allow_unsafe_tools
    assert_includes schema_names(@sessions.last), "synthesize_tool"

    created = opted_in_server.session_manager.create
    @sessions << created
    assert_includes schema_names(created), "synthesize_tool"
  end

  def test_browser_requests_cannot_opt_in_to_disabled_tools
    manager = Rubik::Web::SessionManager.new(default_root_dir: @workspace_dir, snapshot_dir: @snapshot_dir)
    @rack_app = Rubik::Web::App.build(session_manager: manager).freeze.app
    token = fetch_csrf_token

    post "/sessions", { "_csrf" => token, "allow_unsafe_tools" => "true" }, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 201, last_response.status

    session = manager.default_session
    @sessions << session
    refute_includes schema_names(session), "synthesize_tool"
    assert_instance_of Rubik::Web::ToolPolicy::PolicyStub, session.tool_registry.get("synthesize_tool")
  ensure
    manager&.dispose_all!
  end

  # Regression guard for rubik-web#22: the four LSP tools must stay visible
  # whenever LSP_MANAGER is provided.
  def test_lsp_tools_remain_visible_when_lsp_manager_is_provided
    session = build_session
    session.context.provide(Rubik::Coeffects::LSP_MANAGER, Object.new)

    names = schema_names(session)
    LSP_TOOLS.each { |tool_name| assert_includes names, tool_name }
  end

  # Pending on upstream ozgurulukir/rubik#1293 (tracked in rubik-web#22):
  # BaseTool.requires uses const_defined?(:REQUIRES, false), so BaseLSPTool's
  # inherited REQUIRES is ignored and the four LSP tools are advertised even
  # when LSP_MANAGER is absent. Once upstream ships, remove this skip and bump
  # the minimum rubik dependency.
  def test_lsp_tools_are_omitted_when_lsp_manager_is_absent
    skip "Pending upstream ozgurulukir/rubik#1293 (tracked in rubik-web#22): inherited REQUIRES is ignored"

    session = build_session
    names = schema_names(session)
    LSP_TOOLS.each { |tool_name| refute_includes names, tool_name }
  end

  private

  def build_session(**)
    session = Rubik::Web::Session.new(
      root_dir: @workspace_dir,
      snapshot_dir: @snapshot_dir,
      provider: ScriptedProvider.new(["ok"]),
      **
    )
    @sessions << session
    session
  end

  def schema_names(session)
    schema_names_from(session.tool_registry)
  end

  def schema_names_from(registry)
    registry.schemas.map { |schema| schema[:name] }
  end
end
