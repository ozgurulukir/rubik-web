# frozen_string_literal: true

require "securerandom"
require "rubik"
require_relative "session_boot"
require_relative "session_goals"
require_relative "session_model_assignment"
require_relative "session_disposal"
require_relative "session_auto_apply"
require_relative "session_history"
require_relative "session_running_counts"

module Rubik
  module Web
    class Session
      include SessionBoot
      include SessionEvents
      include SessionBangCommands
      include SessionLoopNotices
      include SessionTurnExecution
      include SessionContextWindow
      include SessionTurns
      include SessionGoals
      include SessionModelAssignment
      include SessionDisposal
      include SessionAutoApply
      include SessionHistory
      include SessionRunningCounts

      ID_PATTERN = /\A[a-zA-Z0-9_-]+\z/
      AUTO_APPLY_MODES = ["manual", "on_test", "on_finish", "always"].freeze
      # Upper bound for a worker to observe cooperative cancellation during
      # disposal; a provider that ignores cancellation must not hang teardown.
      DISPOSE_WORKER_TIMEOUT = 10.0

      class TurnInProgressError < Rubik::Web::Error; end
      class DisposedError < Rubik::Web::Error; end
      class TurnCancelledError < Rubik::Web::Error; end

      # Explicit per-session Shell facade passed to Rubik::Orchestrator::Loop
      # and Rubik::Tools::Registry.build_default. Never reads or mutates
      # ambient globals (Rubik.current_shell / Rubik.runtime_manager).
      ShellFacade = Struct.new(
        :session_id,
        :session,
        :recorder,
        :buffer_manager,
        :config,
        :runtime_manager,
        :event_bus,
        :context_index,
        :ast_graph,
        :cache_store,
        :lsp_manager,
        :tool_registry,
        :subagent_supervisor,
        :llm_registry,
        :commands,
        :command_registry,
        :command_runner,
        keyword_init: true
      ) do
        def sync_context_and_ast(files)
          Rubik::ShellSync.sync!(
            files,
            root_dir: buffer_manager&.root_dir || Dir.pwd,
            context_index: context_index,
            ast_graph: ast_graph,
            lsp_manager: lsp_manager,
            cache_store: cache_store
          )
        end

        # Readers consumed by Rubik::REPL::Pruner::Harness and
        # Rubik::Prompt::ContextCompactor ceiling lookups.
        def conversation_history
          session&.conversation_history || []
        end

        def current_model_spec
          return {} unless config && session

          config.model_spec(session.active_role)
        end
      end

      attr_reader :id, :root_dir, :runtime_manager, :context, :event_bus, :config,
                  :buffer_manager, :snapshot_store, :context_index, :ast_graph, :cache_store,
                  :guard, :tool_registry, :llm_router, :llm_registry, :shell, :broadcaster,
                  :approval_broker, :subagent_tracker, :subagent_supervisor,
                  :subagent_notice_router, :recorder, :storage_store, :vakanuvis_harness,
                  :pruner_harness, :created_at, :ui_dialog, :ui_approval, :headless_commands,
                  :dmesg, :task_manager, :skill_manager, :lsp_manager, :mcp_manager, :warmup,
                  :adapter_registry, :snapshot_dir

      def default_snapshot_dir?
        @snapshot_dir_default == true
      end

      def initialize(root_dir:, id: nil, config: nil, llm_router: nil, provider: nil,
                     model: nil, role: nil, snapshot_dir: nil, event_bus: nil, sessions_dir: nil,
                     allow_unsafe_tools: false)
        @allow_unsafe_tools = allow_unsafe_tools == true
        @id = (id || SecureRandom.hex(8)).to_s
        validate_id!(@id)
        @root_dir = File.expand_path(root_dir)
        @model = model
        @role = role || "default"
        @provider = provider
        @turn_mutex = Mutex.new
        @state_mutex = Mutex.new
        @dispose_mutex = Mutex.new
        @dispose_owner = nil
        @config_sync_mutex = Mutex.new
        @state_cv = ConditionVariable.new
        @turn_active = false
        @cancel_requested = false
        @finalizing_turn = false
        @goal_active = false
        @active_goal_state = nil
        @goal_usage = { input: 0, output: 0 }
        @worker_thread = nil
        @active_loop = nil
        @pre_loop_notices = nil
        @active_cancel_token = nil
        @autonomous_turn = false
        @auto_apply_mode = "manual"
        @disposed = false
        @conversation_history = []
        @created_at = Time.now

        begin
          boot_runtime!(event_bus)
          boot_config!(config)
          boot_recorder!(sessions_dir)
          boot_workspace!(snapshot_dir: snapshot_dir, llm_router: llm_router)
          @subagent_notice_router = SubagentNoticeRouter.new(self)
          @subagent_notice_router.wire!
        rescue StandardError
          dispose!
          raise
        end
      end

      def request_approval(kind:, title:, details: {}, options: nil, timeout: ApprovalBroker::DEFAULT_TIMEOUT)
        raise DisposedError, "Cannot request approval because session #{@id} is disposed." if disposed?

        @approval_broker.request(kind: kind, title: title, details: details, options: options, timeout: timeout)
      end

      def disposed?
        @state_mutex.synchronize { @disposed }
      end

      def status
        snapshot = @state_mutex.synchronize do
          {
            id: @id,
            root_dir: @root_dir,
            model: @model,
            role: @role,
            turn_active: @turn_active,
            cancel_requested: @cancel_requested,
            goal_active: @goal_active,
            disposed: @disposed,
            created_at: @created_at.iso8601,
            history_size: @conversation_history.size
          }
        end
        # Live running-work counts (issue #92) are computed outside
        # @state_mutex: each subsystem takes its own lock, so holding
        # the session lock across them could stall turn teardown.
        # running_counts re-checks disposed? after its lock-free
        # count pass, so a teardown landing in between yields
        # disposed:true with zero counts rather than stale positives.
        snapshot.merge(running_counts(snapshot[:disposed]))
      end

      def active_model
        @state_mutex.synchronize { @model }
      end

      def active_role
        @state_mutex.synchronize { @role }
      end

      def set_model!(model: nil, role: nil)
        @state_mutex.synchronize do
          raise DisposedError, "Cannot switch model because session #{@id} is disposed." if @disposed

          @model, @role = validated_model_assignment(model, role)
          { model: @model, role: @role }
        end
      end

      def with_buffer_lock(&)
        @turn_mutex.synchronize(&)
      end
    end
  end
end
