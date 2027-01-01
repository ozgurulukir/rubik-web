# frozen_string_literal: true

require "minitest/autorun"
require "rubygems"

# Docs-consistency guards for issue #57: AGENTS.md section 2 must mirror the
# real upstream coupling surface in lib/rubik/web/**, and docs/TOOL_POLICY.md
# must not claim !allow-cmd is excluded while it is registered live on the
# browser dispatch path. Representative (not exhaustive-scan) assertions keep
# the guard stable against comment wording while pinning the named surfaces.
class TestDocsConsistency < Minitest::Test
  ROOT = File.expand_path("..", __dir__)

  NAMED_SURFACES = [
    "73 beyond-list",
    "Rubik::Buffer::SnapshotStore",
    "Rubik::Orchestrator::AutoApply",
    "Rubik::ShellSync",
    "Rubik::Platform",
    "Rubik::Runtime::SynthesizedCommandContext",
    "Rubik::REPL::CommandRegistry",
    "Rubik::REPL::CommandRunner",
    "Rubik::REPL::Commands::Workspace::ApprovalCommands",
    "Rubik::REPL::CommandParser",
    "Rubik::REPL::Pruner::Service",
    "Rubik::Orchestrator::CancelledError",
    "Rubik::Orchestrator::TaskCancellation",
    "Rubik::Orchestrator::GoalState",
    "Rubik::Orchestrator::GoalLedger::Ledger",
    "Rubik::Orchestrator::Subagent::Supervisor",
    "Rubik::Runtime::TaskManager",
    "Rubik::Runtime::IndexService",
    "Rubik::Runtime::ASTService",
    "Rubik::Runtime::ContextDisposedError",
    "Rubik::Context::Index",
    "Rubik::Context::RootHeuristics",
    "Rubik::AST::Graph",
    "Rubik::AST::CacheStore",
    "Rubik::Kernel::Dmesg",
    "Rubik::Prompt::ContextCompactor",
    "Rubik::Coeffects",
    "Rubik::Storage::Layout.sessions_dir_for",
    "Rubik::Session::Recorder",
    "Rubik::Storage::Service",
    "Rubik::Storage::Vakanuvis::Service",
    "Rubik::Session::Manager",
    "Rubik::Security::Guard",
    "Rubik::Tools::BaseTool",
    "Rubik::Adapter::Registry",
    "Rubik::LLM::Registry",
    "Rubik::Skills::Manager",
    "Rubik::LSP::Manager",
    "Rubik::MCP::Manager",
    "Rubik::UI::Dialog",
    "Rubik::SubagentContract::Notices",
    "Rubik::Text::ConversationRows",
    "Rubik::Log",
    "Rubik::Redactor"
  ].freeze

  def test_agents_section_2_names_the_real_upstream_surface
    section = agents_section_2
    NAMED_SURFACES.each do |constant|
      assert_includes section, constant, "AGENTS.md section 2 must name #{constant} (issue #57)"
    end
  end

  def test_agents_section_2_lists_coeffect_keys
    section = agents_section_2
    ["DMESG", "TASK_MANAGER", "SKILL_MANAGER", "LSP_MANAGER", "MCP_MANAGER", "SUBAGENT_SUPERVISOR",
     "SHELL", "UI_DIALOG", "UI_APPROVAL", "GUARD", "GOAL_STATE", "GOAL_LEDGER", "STORAGE_STORE",
     "TASK_CANCELLATION"].each do |key|
      assert_includes section, key, "AGENTS.md section 2 must list coeffect key #{key}"
    end
  end

  def test_tool_policy_does_not_falsely_exclude_allow_cmd
    policy = read_doc("docs/TOOL_POLICY.md")
    refute_includes policy, "| `!allow-cmd`, `!allow-dir`",
                    "TOOL_POLICY must not list !allow-cmd as excluded alongside !allow-dir (issue #57)"
    assert_includes policy, "`!allow-cmd`"
    assert_includes policy, "intentional exception"
    assert_includes policy, "headless_commands.rb:82"
    assert_includes policy, "agent_caller: false"
  end

  def test_tool_policy_matches_live_registration_in_headless_commands
    source = read_doc("lib/rubik/web/headless_commands.rb")
    assert_includes source, "ApprovalCommands.register_allow_cmd_command(@registry)"
    assert_includes source, "agent_caller: false"
    policy = read_doc("docs/TOOL_POLICY.md")
    assert_includes policy, "register_allow_cmd_command(@registry)"
  end

  RUBIK_REQUIREMENT_DOCS = [
    "README.md",
    "docs/DESIGN.md",
    "website/content/index.md",
    "website/content/docs/index.md",
    "website/content/docs/getting-started.md",
    "website/content/docs/architecture.md"
  ].freeze

  def test_documented_rubik_version_matches_gemspec
    spec = Gem::Specification.load(File.join(ROOT, "rubik-web.gemspec"))
    rubik = spec.dependencies.find { |dep| dep.name == "rubik" }
    requirement = rubik.requirement.to_s

    RUBIK_REQUIREMENT_DOCS.each do |doc|
      text = read_doc(doc).gsub("&gt;", ">").gsub("&lt;", "<")
      assert_includes text, requirement, "#{doc} must document rubik #{requirement}"
      refute_match(/rubik[^\n]{0,15}>=\s*0\.2[67]\.0/, text,
                   "#{doc} still advertises an older rubik floor")
    end
  end

  private

  def read_doc(relative)
    File.read(File.join(ROOT, relative))
  end

  def agents_section_2
    agents = read_doc("AGENTS.md")
    section = agents.split("### 2. Pure-Ruby Embed Boundary Invariant", 2).last
    section.split("### 3.", 2).first
  end
end
