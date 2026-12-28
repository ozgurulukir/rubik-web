# frozen_string_literal: true

module Rubik
  module Web
    # Default-safe tool-exposure policy enforced at the rubik-web embed
    # boundary immediately after Rubik::Tools::Registry.build_default.
    #
    # Disabled tools are swapped (rather than simply unregistered) with a
    # fail-closed PolicyStub whose REQUIRES references an intentionally
    # unsatisfied coeffect. That keeps them out of Registry#schemas (so the LLM
    # never sees them) while Registry#get still returns an object whose
    # #execute raises an actionable PolicyError instead of a generic
    # missing-tool error.
    module ToolPolicy
      # Never provided by any session; exists solely to fail the coeffect gate.
      UNSATISFIED_COEFFECT = "web_policy_disabled"

      # Runtime synthesis / service mutation / REPL tools that break
      # per-session isolation in a multi-session Puma server.
      DISABLED_TOOLS = [
        "synthesize_tool",
        "synthesize_command",
        "unsynthesize",
        "provide_service",
        "repair_runtime_service",
        "exec_repl_command"
      ].freeze

      class PolicyError < Rubik::Web::Error; end

      # Fail-closed stand-in for a tool disabled by the Web UI policy.
      class PolicyStub < Rubik::Tools::BaseTool
        REQUIRES = [UNSATISFIED_COEFFECT].freeze

        def initialize(tool_name)
          super(
            name: tool_name,
            description: "Disabled by the rubik-web Web UI tool-exposure policy.",
            risk: :read,
            params_schema: { type: "object", properties: {} }
          )
        end

        def execute(_args = {})
          raise PolicyError,
                "Tool '#{name}' is disabled by the rubik-web Web UI tool-exposure policy. " \
                "Web sessions do not expose runtime synthesis, service mutation, or REPL command tools " \
                "because they break per-session isolation. " \
                "To opt in locally, start the server with --allow-unsafe-tools " \
                "(or Rubik::Web::Server.new(allow_unsafe_tools: true)) at your own risk; " \
                "browser requests cannot change this policy."
        end
      end

      # Applies the policy to +registry+ in place. Opt-in is strictly a local
      # server configuration decision — never derived from browser input.
      def self.apply!(registry, allow_unsafe_tools: false)
        return registry if allow_unsafe_tools == true

        DISABLED_TOOLS.each do |tool_name|
          next unless registry.get(tool_name)

          registry.swap(tool_name, PolicyStub.new(tool_name))
        end
        registry
      end
    end
  end
end
