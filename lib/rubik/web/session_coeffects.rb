# frozen_string_literal: true

module Rubik
  module Web
    # Session-scoped coeffect construction and disposal wiring. Every service
    # is owned by this session's runtime context; nothing is published to
    # ambient Rubik globals (Rubik.current_shell / Rubik.runtime_manager).
    module SessionCoeffects
      private

      def boot_coeffects!(llm_router:)
        root_ctx = @runtime_manager.context

        @dmesg = Rubik::Kernel::Dmesg.new
        root_ctx.provide(Rubik::Coeffects::DMESG, @dmesg)

        @task_manager = Rubik::Runtime::TaskManager.new(
          guard: @guard, context: root_ctx, root_dir: @root_dir
        )
        root_ctx.provide(Rubik::Coeffects::TASK_MANAGER, @task_manager)

        home_dir = session_home_dir
        @context_index = Rubik::Context::Index.new(root_dir: @root_dir)
        @cache_store = Rubik::AST::CacheStore.new(root_dir: @root_dir, home_dir: home_dir)
        @ast_graph = Rubik::AST::Graph.new
        load_ast_cache!

        Rubik::Runtime::IndexService.register(@runtime_manager, @context_index)
        Rubik::Runtime::ASTService.register(@runtime_manager, @ast_graph, cache_store: @cache_store)

        @skill_manager = Rubik::Skills::Manager.new(
          config: @config, root_dir: @root_dir, home_dir: home_dir,
          runtime_context: root_ctx
        )
        root_ctx.provide(Rubik::Coeffects::SKILL_MANAGER, @skill_manager)
        @context.on_dispose { @skill_manager.close_epoch! }

        boot_storage!
        boot_optional_coeffects!(root_ctx)
        boot_llm_and_shell!(llm_router: llm_router)
        boot_chronicler_and_pruner!

        @warmup = WorkspaceWarmup.new(
          runtime_manager: @runtime_manager, context_index: @context_index,
          ast_graph: @ast_graph, cache_store: @cache_store,
          buffer_manager: @buffer_manager, root_dir: @root_dir,
          config: @config, ctx: @context
        )
        @warmup.start
      end

      # Called after boot_tools! so the skill epoch and MCP proxy tools attach
      # to the concrete session registry.
      def boot_tool_epochs!
        @mcp_manager.tools_registry = @tool_registry if @mcp_manager
        @skill_manager.open_epoch!(@tool_registry)
        @mcp_manager&.load_from_config(@config, async: Rubik::Platform.async_knob(@config, "mcp.async_load"))
      end

      # Shared Storage plane: provides STORAGE_STORE on the session context
      # so storage/show_file/vakanuvis tools and rubik://storage URIs resolve.
      def boot_storage!
        @storage_store = Rubik::Storage::Service.build(config: @config, root_dir: @root_dir)
        Rubik::Storage::Service.register(@runtime_manager, @storage_store)
      end

      # Bound only after STORAGE_STORE, SHELL, and SUBAGENT_SUPERVISOR exist.
      # Both services own disposable child contexts, so @runtime_manager.dispose!
      # cascades worker shutdown and EventBus unsubscription.
      def boot_chronicler_and_pruner!
        @vakanuvis_harness = Rubik::Storage::Vakanuvis::Service.bind(
          @runtime_manager, config: @config, event_bus: @event_bus
        )
        @pruner_harness = Rubik::REPL::Pruner::Service.bind(
          @runtime_manager, config: @config, event_bus: @event_bus
        )
      end

      def boot_optional_coeffects!(root_ctx)
        @lsp_manager = build_lsp_manager
        if @lsp_manager
          root_ctx.provide(Rubik::Coeffects::LSP_MANAGER, @lsp_manager)
          @context.on_dispose { @lsp_manager&.stop_all }
        end

        @mcp_manager = build_mcp_manager
        return unless @mcp_manager

        root_ctx.provide(Rubik::Coeffects::MCP_MANAGER, @mcp_manager)
        @context.on_dispose { @mcp_manager&.stop_all }
      end

      def build_lsp_manager
        return nil unless lsp_explicitly_enabled?

        Rubik::LSP::Manager.new(
          config: @config, root_dir: @root_dir,
          runtime_manager: @runtime_manager, context: @runtime_manager.context
        )
      end

      # Rubik's DEFAULT_CONFIG sets lsp.enabled=true, so a plain Config.get
      # check would arm LSP for every web session. Require an explicit opt-in
      # in a non-default config layer (or a Hash config) so unconfigured
      # sessions stay dormant with zero child processes.
      def lsp_explicitly_enabled?
        return Rubik::Config.get(@config, "lsp.enabled", false) == true unless @config.respond_to?(:global_layer) && @config.respond_to?(:project_layer)

        layers = [@config.session_layer, @config.env_layer, @config.project_layer, @config.global_layer]
        explicit = layers.filter_map do |layer|
          next unless layer.is_a?(Hash)

          lsp = layer["lsp"] || layer[:lsp]
          lsp["enabled"] if lsp.is_a?(Hash)
        end
        explicit.first == true
      end

      # MCP::Manager#enabled? returns true when config is nil, so gate on
      # explicitly configured servers rather than enabled? alone.
      def build_mcp_manager
        servers = Rubik::Config.get(@config, "mcp.servers", {})
        return nil unless servers.is_a?(Hash) && !servers.empty?
        return nil if Rubik::Config.get(@config, "mcp.enabled", true) == false

        Rubik::MCP::Manager.new(
          config: @config, root_dir: @root_dir, runtime_manager: @runtime_manager,
          context: @runtime_manager.context, guard: @guard
        )
      end

      def boot_llm_and_shell!(llm_router:)
        @llm_router = llm_router || (@provider ? nil : Rubik::LLM::Router.new(config: @config))
        @llm_registry = @llm_router&.registry || Rubik::LLM::Registry.new(@config)
        @subagent_supervisor = build_subagent_supervisor
        @runtime_manager.context.provide(Rubik::Coeffects::SUBAGENT_SUPERVISOR, @subagent_supervisor)
        @context.on_dispose { @subagent_supervisor&.shutdown_all }

        @headless_commands = HeadlessCommands.new(self)
        @shell = Session::ShellFacade.new(
          session_id: @id, session: self, recorder: @recorder, buffer_manager: @buffer_manager,
          config: @config, runtime_manager: @runtime_manager, event_bus: @event_bus,
          context_index: @context_index, ast_graph: @ast_graph, cache_store: @cache_store,
          lsp_manager: @lsp_manager, tool_registry: nil, subagent_supervisor: @subagent_supervisor,
          llm_registry: @llm_registry,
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
        wire_guard_allowlist_sync!
      end

      def wire_guard_allowlist_sync!
        return unless @config.respond_to?(:on_change) && @guard.respond_to?(:set_allowed_commands)

        unsub = @config.on_change("security.command_allowlist") do |_key, val, _old|
          @guard.set_allowed_commands(Array(val))
        end
        @context.on_dispose { unsub.call if unsub.respond_to?(:call) }
      end

      def load_ast_cache!
        @ast_graph.load_from_cache(@cache_store)
      rescue StandardError => e
        # A malformed cache is a miss, never a reason to fail session boot.
        if defined?(Rubik::Log) && Rubik::Log.respond_to?(:warn)
          Rubik::Log.warn(:web, "[SessionBoot] ignoring corrupt AST cache for session #{@id}: #{e.class}: #{PayloadSanitizer.redact_error_message(e)}")
        end
      end

      def session_home_dir
        config_home = @config.home_dir if @config.respond_to?(:home_dir)
        config_home || Rubik::Platform.home_dir
      end
    end
  end
end
