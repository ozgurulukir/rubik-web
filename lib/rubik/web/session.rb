# frozen_string_literal: true

require "securerandom"
require "rubik"

module Rubik
  module Web
    class Session
      include SessionEvents
      include SessionTurns

      ID_PATTERN = /\A[a-zA-Z0-9_-]+\z/

      class TurnInProgressError < Rubik::Web::Error; end
      class DisposedError < Rubik::Web::Error; end
      class TurnCancelledError < Rubik::Web::Error; end

      # Explicit per-session Shell facade passed to Rubik::Orchestrator::Loop
      # and Rubik::Tools::Registry.build_default. Never reads or mutates
      # ambient globals (Rubik.current_shell / Rubik.runtime_manager).
      ShellFacade = Struct.new(
        :session_id,
        :recorder,
        :buffer_manager,
        :config,
        :runtime_manager,
        :event_bus,
        :context_index,
        :lsp_manager,
        :tool_registry,
        :subagent_supervisor,
        :commands,
        keyword_init: true
      )

      attr_reader :id, :root_dir, :runtime_manager, :context, :event_bus, :config,
                  :buffer_manager, :snapshot_store, :context_index, :tool_registry,
                  :llm_router, :shell, :broadcaster, :approval_broker, :subagent_tracker,
                  :subagent_supervisor, :subagent_notice_router, :recorder, :created_at,
                  :ui_dialog, :ui_approval

      def initialize(root_dir:, id: nil, config: nil, llm_router: nil, provider: nil,
                     model: nil, role: nil, snapshot_dir: nil, event_bus: nil, sessions_dir: nil)
        @id = (id || SecureRandom.hex(8)).to_s
        validate_id!(@id)
        @root_dir = File.expand_path(root_dir)
        @model = model
        @role = role || "default"
        @provider = provider
        @turn_mutex = Mutex.new
        @state_mutex = Mutex.new
        @turn_active = false
        @cancel_requested = false
        @worker_thread = nil
        @active_loop = nil
        @active_cancel_token = nil
        @autonomous_turn = false
        @disposed = false
        @conversation_history = []
        @created_at = Time.now

        boot_runtime!(event_bus)
        boot_recorder!(sessions_dir)
        boot_workspace!(config: config, snapshot_dir: snapshot_dir, llm_router: llm_router)
        @subagent_notice_router = SubagentNoticeRouter.new(self)
        @subagent_notice_router.wire!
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

          @model = model.to_s unless model.nil?
          @role = role.to_s unless role.nil?
          { model: @model, role: @role }
        end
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

      def with_buffer_lock(&)
        @turn_mutex.synchronize(&)
      end

      def dispose!
        worker = nil
        already_disposed = @state_mutex.synchronize do
          next true if @disposed

          @disposed = true
          @cancel_requested = true if @turn_active
          worker = @worker_thread
          false
        end
        return nil if already_disposed

        @approval_broker.cancel_all!
        @broadcaster.close
        cancel_turn
        worker ||= @state_mutex.synchronize { @worker_thread }
        if worker && worker != Thread.current
          worker.join(1.0)
          if worker.alive? && defined?(Rubik::Log) && Rubik::Log.respond_to?(:warn)
            Rubik::Log.warn(:web, "[Session] turn worker for session #{@id} did not stop within the dispose grace period")
          end
        end
        @context.dispose
        @runtime_manager.dispose!
        nil
      end

      private

      def boot_runtime!(event_bus)
        @runtime_manager = Rubik::Runtime::Manager.new
        @context = @runtime_manager.context.extend

        @broadcaster = Broadcaster.new
        @context.on_dispose { @broadcaster.close }

        @approval_broker = ApprovalBroker.new(
          on_event: ->(event, data) { @broadcaster.publish(event: event, data: data.merge(session_id: @id)) }
        )
        @context.on_dispose { @approval_broker.cancel_all! }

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
        @config = config || Rubik::Config.new(root_dir: @root_dir)
        @config.event_bus = @event_bus

        @buffer_manager = Rubik::Buffer::Manager.new(root_dir: @root_dir, event_bus: @event_bus, config: @config)
        @snapshot_store = Rubik::Buffer::SnapshotStore.new(storage_dir: snapshot_dir || default_snapshot_dir)
        @buffer_manager.snapshot_store = @snapshot_store

        @context_index = Rubik::Context::Index.new(root_dir: @root_dir)
        @llm_router = llm_router || (@provider ? nil : Rubik::LLM::Router.new(config: @config))
        @subagent_supervisor = build_subagent_supervisor
        @runtime_manager.context.provide(Rubik::Coeffects::SUBAGENT_SUPERVISOR, @subagent_supervisor)
        @context.on_dispose { @subagent_supervisor&.shutdown_all }

        @shell = ShellFacade.new(
          session_id: @id, recorder: @recorder, buffer_manager: @buffer_manager,
          config: @config, runtime_manager: @runtime_manager, event_bus: @event_bus,
          context_index: @context_index, lsp_manager: nil, tool_registry: nil,
          subagent_supervisor: @subagent_supervisor, commands: {}
        )
        @runtime_manager.context.provide(Rubik::Coeffects::SHELL, @shell)

        # Human-dialog coeffect for the ask_question tool: questions block
        # the turn worker on the ApprovalBroker and render as inline
        # browser cards. Without this provide the tool fails closed with
        # "no UI dialog is available in this runtime context".
        @ui_dialog = WebDialog.new(broker: @approval_broker, disposed: -> { disposed? })
        @runtime_manager.context.provide(Rubik::Coeffects::UI_DIALOG, @ui_dialog)

        # UI-agnostic yes/no approval coeffect (upstream #1253): consumers
        # resolving UI_APPROVAL from the session context (e.g. REPL
        # Confirmations#ask_yes_no) delegate to the ApprovalBroker here.
        # The prompt blocks the caller on the broker and renders as a
        # Permission card; approve -> true, deny -> false, timeout or
        # cancel -> nil so the caller falls back to its fail-closed
        # default answer.
        @ui_approval = build_ui_approval_callback
        @runtime_manager.context.provide(Rubik::Coeffects::UI_APPROVAL, @ui_approval)

        @tool_registry = Rubik::Tools::Registry.build_default(
          buffer_manager: @buffer_manager, shell: @shell, runtime_manager: @runtime_manager,
          config: @config, root_dir: @root_dir, context_index: @context_index,
          subagent_supervisor: @subagent_supervisor
        )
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
            title: prompt.to_s,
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
        return if ID_PATTERN.match?(value)

        raise ArgumentError, "Invalid session id '#{value}'. Allowed characters: letters, digits, underscores, hyphens."
      end

      def default_snapshot_dir
        File.join(Rubik::Platform.home_dir, ".rubik", "snapshots", "web-#{@id}")
      end
    end
  end
end
