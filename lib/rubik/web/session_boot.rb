# frozen_string_literal: true

module Rubik
  module Web
    # Session boot concerns: runtime context, durable transcript recorder,
    # virtual-buffer workspace, coeffects, tools, and identity validation.
    module SessionBoot
      private

      def boot_runtime!(event_bus)
        @runtime_manager = Rubik::Runtime::Manager.new
        @context = @runtime_manager.context.extend

        @broadcaster = Broadcaster.new
        @context.on_dispose { @broadcaster.close }

        @approval_broker = ApprovalBroker.new(
          on_event: lambda do |event, data|
            @broadcaster.publish(event: event, data: PayloadSanitizer.sanitize(data.merge(session_id: @id)))
          end
        )
        @context.on_dispose { @approval_broker.dispose! }

        @subagent_tracker = SubagentTracker.new
        @owns_event_bus = event_bus.nil?
        @event_bus = event_bus || Rubik::EventBus.new
        @context.on_dispose { @event_bus.stop } if @owns_event_bus
        subscribe_event_bus!
      end

      # Appends to <sessions_dir>/<id>.jsonl so resumed sessions keep one
      # durable transcript and show up in Rubik's own session listings.
      def boot_recorder!(sessions_dir)
        dir = sessions_dir || File.join(@root_dir, ".rubik", "sessions")
        @recorder = Rubik::Session::Recorder.new(sessions_dir: dir, session_name: "#{@id}.jsonl", root_dir: @root_dir)
        return unless File.exist?(@recorder.session_file)

        @recorder.switch_session_file(@recorder.session_file, cleanup_empty_current: false)
      end

      def boot_workspace!(config:, snapshot_dir:, llm_router:)
        boot_buffers!(config: config, snapshot_dir: snapshot_dir)
        boot_coeffects!(llm_router: llm_router)
        boot_tools!
      end

      def boot_buffers!(config:, snapshot_dir:)
        @config = config || Rubik::Config.new(root_dir: @root_dir)
        @config.event_bus = @event_bus

        # One config-backed policy guard shared by the buffer manager, tools,
        # and sandbox so security.approval_mode reaches the shell approval path.
        @guard = Rubik::Security::Guard.for_config(@config, root_dir: @root_dir)
        @buffer_manager = Rubik::Buffer::Manager.new(root_dir: @root_dir, event_bus: @event_bus, config: @config, guard: @guard)
        @snapshot_store = Rubik::Buffer::SnapshotStore.new(storage_dir: snapshot_dir || default_snapshot_dir)
        @buffer_manager.snapshot_store = @snapshot_store
      end

      def boot_coeffects!(llm_router:)
        @context_index = Rubik::Context::Index.new(root_dir: @root_dir)
        @cache_store = Rubik::AST::CacheStore.new(root_dir: @root_dir)
        @ast_graph = Rubik::AST::Graph.new
        begin
          @ast_graph.load_from_cache(@cache_store)
        rescue StandardError => e
          # A malformed cache is a miss, never a reason to fail session boot.
          Rubik::Log.warn(:web, "[SessionBoot] ignoring corrupt AST cache for session #{@id}: #{e.class}: #{e.message}") if defined?(Rubik::Log) && Rubik::Log.respond_to?(:warn)
        end

        @llm_router = llm_router || (@provider ? nil : Rubik::LLM::Router.new(config: @config))
        @subagent_supervisor = build_subagent_supervisor
        @runtime_manager.context.provide(Rubik::Coeffects::SUBAGENT_SUPERVISOR, @subagent_supervisor)
        @context.on_dispose { @subagent_supervisor&.shutdown_all }

        @headless_commands = HeadlessCommands.new(self)
        @shell = Session::ShellFacade.new(
          session_id: @id, recorder: @recorder, buffer_manager: @buffer_manager,
          config: @config, runtime_manager: @runtime_manager, event_bus: @event_bus,
          context_index: @context_index, ast_graph: @ast_graph, cache_store: @cache_store,
          lsp_manager: nil, tool_registry: nil, subagent_supervisor: @subagent_supervisor,
          commands: @headless_commands.registry.to_h,
          command_registry: @headless_commands.registry,
          command_runner: @headless_commands.runner
        )
        @runtime_manager.context.provide(Rubik::Coeffects::SHELL, @shell)

        @ui_dialog = WebDialog.new(broker: @approval_broker, disposed: -> { disposed? })
        @runtime_manager.context.provide(Rubik::Coeffects::UI_DIALOG, @ui_dialog)

        @ui_approval = build_ui_approval_callback
        @runtime_manager.context.provide(Rubik::Coeffects::UI_APPROVAL, @ui_approval)

        # The guard holds a live shell back-reference for UI_APPROVAL resolution;
        # clear it on disposal so no session-scoped facade leaks past teardown.
        @guard.shell = @shell
        @runtime_manager.context.provide(Rubik::Coeffects::GUARD, @guard)
        @context.on_dispose { @guard.shell = nil if @guard.shell.equal?(@shell) }
      end

      def boot_tools!
        @tool_registry = Rubik::Tools::Registry.build_default(
          buffer_manager: @buffer_manager, shell: @shell, runtime_manager: @runtime_manager,
          config: @config, root_dir: @root_dir, context_index: @context_index,
          subagent_supervisor: @subagent_supervisor
        )
        ToolPolicy.apply!(@tool_registry, allow_unsafe_tools: @allow_unsafe_tools)
        @shell.tool_registry = @tool_registry
        @subagent_supervisor.tool_registry = @tool_registry
      end

      def build_ui_approval_callback
        broker = @approval_broker
        disposed_probe = -> { disposed? }
        lambda do |prompt, default: "n"|
          return nil if disposed_probe.call

          result = broker.request(
            kind: "approval",
            title: PayloadSanitizer.redact_text(prompt.to_s),
            details: { "default" => default.to_s },
            timeout: WebDialog::DEFAULT_TIMEOUT
          )
          result[:decision] == "approve"
        rescue ApprovalBroker::TimeoutError, ApprovalBroker::CancelledError
          nil
        end
      end

      def build_subagent_supervisor
        Rubik::Orchestrator::Subagent::Supervisor.new(
          root_context: @runtime_manager.context,
          buffer_manager: @buffer_manager,
          tool_registry: nil,
          provider: @provider,
          router: @llm_router,
          config: @config,
          root_dir: @root_dir,
          event_bus: @event_bus
        )
      end

      def normalize_history_messages(messages)
        messages.filter_map do |msg|
          next unless msg.is_a?(Hash)

          role = (msg[:role] || msg["role"]).to_s
          content = (msg[:content] || msg["content"]).to_s
          next unless ["user", "assistant"].include?(role) && !content.strip.empty?

          { role: role, content: content }
        end
      end

      def validate_id!(value)
        return if Session::ID_PATTERN.match?(value)

        raise ArgumentError, "Invalid session id '#{value}'. Allowed characters: letters, digits, underscores, hyphens."
      end

      def default_snapshot_dir
        File.join(Rubik::Platform.home_dir, ".rubik", "snapshots", "web-#{@id}")
      end
    end
  end
end
