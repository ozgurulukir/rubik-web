# frozen_string_literal: true

require "securerandom"
require "rubik"
require_relative "session_boot"
require_relative "session_goals"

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
                  :adapter_registry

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
        @config_sync_mutex = Mutex.new
        @state_cv = ConditionVariable.new
        @turn_active = false
        @cancel_requested = false
        @goal_active = false
        @active_goal_state = nil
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
        @state_mutex.synchronize do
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
      end

      def conversation_history
        @state_mutex.synchronize { @conversation_history.map(&:dup) }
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

      # Explicit per-session opt-in policy. Kept in memory only: never writes
      # ~/.rubik config and never defaults to auto-apply.
      def auto_apply_mode
        @state_mutex.synchronize { @auto_apply_mode }
      end

      def set_auto_apply_mode!(mode)
        normalized = mode.to_s.downcase
        raise ArgumentError, "Invalid auto-apply mode '#{mode}'. Allowed: #{AUTO_APPLY_MODES.join(', ')}." unless AUTO_APPLY_MODES.include?(normalized)

        @config_sync_mutex.synchronize do
          @state_mutex.synchronize do
            raise DisposedError, "Cannot change auto-apply policy because session #{@id} is disposed." if @disposed
            raise TurnInProgressError, "Cannot change auto-apply policy while a turn is active for session #{@id}." if @turn_active
          end

          rollback = sync_auto_apply_config!(normalized)
          commit_error = @state_mutex.synchronize do
            if @disposed
              DisposedError.new("Cannot change auto-apply policy because session #{@id} is disposed.")
            elsif @turn_active
              TurnInProgressError.new("Cannot change auto-apply policy while a turn is active for session #{@id}.")
            else
              @auto_apply_mode = normalized
              nil
            end
          end
          if commit_error
            rollback&.call
            raise commit_error
          end
        end
        @broadcaster&.publish(
          event: "buffer_updated",
          data: PayloadSanitizer.sanitize(session_id: @id, action: "auto_apply_mode", mode: normalized)
        )
        normalized
      end

      def auto_apply_allowed?(trigger, tool: nil)
        Rubik::Orchestrator::AutoApply.apply?(@config, trigger: trigger, tool: tool, mode: auto_apply_mode)
      end

      # True when env/project/global config forbids model-initiated apply_buffer.
      def model_apply_forbidden_by_config?
        @config_forbids_model_apply == true
      end

      # True when the model is permitted to invoke apply_buffer in this session.
      def model_can_apply?
        @state_mutex.synchronize { @auto_apply_mode != "manual" && !@config_forbids_model_apply }
      end

      def load_history!(messages)
        raise ArgumentError, "History messages must be an Array." unless messages.is_a?(Array)

        normalized = normalize_history_messages(messages)

        @state_mutex.synchronize do
          raise DisposedError, "Cannot load history because session #{@id} is disposed." if @disposed
          raise TurnInProgressError, "Cannot load history while a turn is active for session #{@id}." if @turn_active

          @conversation_history = normalized
          @conversation_history.size
        end
      end

      # Clears in-memory conversation turns during an active turn (!clear).
      # Unlike load_history!, this is safe to call while @turn_active is true.
      def clear_conversation!
        @state_mutex.synchronize do
          raise DisposedError, "Cannot clear history because session #{@id} is disposed." if @disposed

          count = @conversation_history.size
          @conversation_history = []
          count
        end
      end

      def with_buffer_lock(&)
        @turn_mutex.synchronize(&)
      end

      def dispose!
        already_disposed = @state_mutex.synchronize do
          next true if @disposed

          @disposed = true
          @cancel_requested = true if @turn_active
          false
        end
        return nil if already_disposed

        # Cancel cooperative work and pending approvals before tearing down
        # the runtime: the worker observes the token while its context and
        # subagent supervisor are still alive.
        cancel_turn
        @approval_broker&.dispose!
        @broadcaster&.close

        await_worker_shutdown
        @context&.dispose
        @runtime_manager&.dispose!
        nil
      end

      private

      # Validates a requested model/role assignment against the config
      # allowlist (see ModelService.allowlist_for) and returns the new
      # [model, role] pair. A request that defines a new state must match
      # an allowlisted entry exactly once resolved (role+model pair, or
      # the role's configured model, or the model alone when it is
      # unambiguous); an empty pair keeps the current state unchanged.
      # When no allowlist can be extracted (e.g. stub configs), any
      # non-empty model/role pair is accepted.
      def validated_model_assignment(model, role)
        raise ArgumentError, "Model cannot be empty." if !model.nil? && model.to_s.strip.empty?
        raise ArgumentError, "Role cannot be empty." if !role.nil? && role.to_s.strip.empty?

        new_model = model&.to_s&.strip
        new_role = role&.to_s&.strip

        return [@model, @role] if new_model.nil? && new_role.nil?

        entries = ModelService.allowlist_for(@config)
        return [new_model || @model, new_role || @role] if entries.empty?

        entry = match_allowlisted_entry(entries, new_model, new_role)
        unless entry
          raise ArgumentError,
                allowlist_mismatch_message(new_model, new_role, entries)
        end

        [new_model || entry[:name], new_role || entry[:role]]
      end

      def match_allowlisted_entry(entries, model, role)
        candidates = entries
        candidates = candidates.select { |e| e[:role] == role } if role
        if model&.include?("/")
          provider, name = model.split("/", 2)
          candidates = candidates.select { |e| e[:provider] == provider && e[:name] == name }
        elsif model
          candidates = candidates.select { |e| e[:name] == model }
        end
        candidates.first if candidates.size == 1
      end

      def allowlist_mismatch_message(model, role, entries)
        available = entries.map { |e| "#{e[:provider]}/#{e[:name]} (#{e[:role]})" }.join(", ")
        requested = []
        requested << "role '#{role}'" if role
        requested << "model '#{model}'" if model
        "Cannot switch model: #{requested.join(' + ')} does not match any allowlisted model. Available: #{available}."
      end

      # Waits until the turn slot is released AND the worker thread has
      # exited, so a registration racing with dispose! cannot join after the
      # runtime is gone. Skipped when called from the worker itself to avoid
      # self-deadlock.
      def await_worker_shutdown
        worker = @state_mutex.synchronize { @worker_thread }
        return if worker == Thread.current

        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + DISPOSE_WORKER_TIMEOUT
        @state_mutex.synchronize do
          while @turn_active
            remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
            break if remaining <= 0

            @state_cv.wait(@state_mutex, remaining)
          end
          worker ||= @worker_thread
        end
        return if worker.nil? || worker == Thread.current

        remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        worker.join(remaining) if remaining.positive?
        return unless worker.alive?
        return unless defined?(Rubik::Log) && Rubik::Log.respond_to?(:warn)

        Rubik::Log.warn(:web, "[Session] turn worker for session #{@id} did not stop within #{DISPOSE_WORKER_TIMEOUT}s dispose timeout")
      end
    end
  end
end
