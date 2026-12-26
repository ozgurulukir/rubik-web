# frozen_string_literal: true

require "securerandom"
require "rubik"

module Rubik
  module Web
    class Session
      include SessionEvents

      ID_PATTERN = /\A[a-zA-Z0-9_-]+\z/

      class TurnInProgressError < Rubik::Web::Error; end
      class DisposedError < Rubik::Web::Error; end
      class TurnCancelledError < Rubik::Web::Error; end

      RecorderFacade = Struct.new(:session_id, keyword_init: true)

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
        keyword_init: true
      )

      attr_reader :id, :root_dir, :runtime_manager, :context, :event_bus, :config,
                  :buffer_manager, :snapshot_store, :context_index, :tool_registry,
                  :llm_router, :shell, :broadcaster, :approval_broker, :subagent_tracker

      def initialize(root_dir:, id: nil, config: nil, llm_router: nil, provider: nil,
                     model: nil, role: nil, snapshot_dir: nil, event_bus: nil)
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
        @disposed = false
        @conversation_history = []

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

        @config = config || Rubik::Config.new(root_dir: @root_dir)
        @config.event_bus = @event_bus

        @buffer_manager = Rubik::Buffer::Manager.new(
          root_dir: @root_dir,
          event_bus: @event_bus,
          config: @config
        )
        @snapshot_store = Rubik::Buffer::SnapshotStore.new(
          storage_dir: snapshot_dir || default_snapshot_dir
        )
        @buffer_manager.snapshot_store = @snapshot_store

        @context_index = Rubik::Context::Index.new(root_dir: @root_dir)
        @shell = ShellFacade.new(
          session_id: @id,
          recorder: RecorderFacade.new(session_id: @id),
          buffer_manager: @buffer_manager,
          config: @config,
          runtime_manager: @runtime_manager,
          event_bus: @event_bus,
          context_index: @context_index,
          lsp_manager: nil,
          tool_registry: nil
        )
        @runtime_manager.context.provide(Rubik::Coeffects::SHELL, @shell)

        @tool_registry = Rubik::Tools::Registry.build_default(
          buffer_manager: @buffer_manager,
          shell: @shell,
          runtime_manager: @runtime_manager,
          config: @config,
          root_dir: @root_dir,
          context_index: @context_index
        )
        @shell.tool_registry = @tool_registry

        @llm_router = llm_router || (@provider ? nil : Rubik::LLM::Router.new(config: @config))
      end

      def turn_active?
        @state_mutex.synchronize { @turn_active }
      end

      def cancel_requested?
        @state_mutex.synchronize { @cancel_requested }
      end

      def request_approval(kind:, title:, details: {}, options: nil, timeout: ApprovalBroker::DEFAULT_TIMEOUT)
        raise DisposedError, "Cannot request approval because session #{@id} is disposed." if disposed?

        @approval_broker.request(kind: kind, title: title, details: details, options: options, timeout: timeout)
      end

      # rubocop:disable-next Naming/PredicateMethod
      def cancel_turn
        worker = nil
        active = @state_mutex.synchronize do
          next false unless @turn_active

          @cancel_requested = true
          worker = @worker_thread
          true
        end
        @approval_broker.cancel_all!
        return false unless active

        worker.raise(TurnCancelledError, "Turn cancelled by user") if worker&.alive? && worker != Thread.current
        true
      end

      def disposed?
        @state_mutex.synchronize { @disposed }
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

        normalized = messages.filter_map do |msg|
          next unless msg.is_a?(Hash)

          role = (msg[:role] || msg["role"]).to_s
          content = (msg[:content] || msg["content"]).to_s
          next unless ["user", "assistant"].include?(role) && !content.strip.empty?

          { role: role, content: content }
        end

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

      def run_turn(prompt, on_step: nil, model: nil, plan_only: false)
        acquire_turn_slot!

        begin
          execute_turn(prompt, on_step: on_step, model: model, plan_only: plan_only)
        ensure
          release_turn_slot!
        end
      end

      def start_turn(prompt, model: nil, plan_only: false)
        acquire_turn_slot!

        thread = Thread.new do
          raise TurnCancelledError if cancel_requested?

          @broadcaster.publish(
            event: "turn_started",
            data: { session_id: @id, prompt: prompt.to_s, plan_only: plan_only }
          )

          result = execute_turn(
            prompt,
            on_step: lambda { |ev|
              raise TurnCancelledError if cancel_requested?

              @broadcaster.publish(normalize_step_event(ev))
            },
            model: model,
            plan_only: plan_only
          )

          raise TurnCancelledError if cancel_requested?

          @broadcaster.publish(
            event: "turn_completed",
            data: { session_id: @id, output: extract_assistant_text(result) }
          )
        rescue TurnCancelledError
          @broadcaster.publish(
            event: "turn_cancelled",
            data: { session_id: @id }
          )
        rescue => e
          if cancel_requested?
            @broadcaster.publish(
              event: "turn_cancelled",
              data: { session_id: @id }
            )
          else
            @broadcaster.publish(
              event: "turn_error",
              data: { session_id: @id, error: e.class.name, message: sanitize_error_message(e) }
            )
          end
        ensure
          Thread.handle_interrupt(TurnCancelledError => :never) do
            @state_mutex.synchronize do
              @worker_thread = nil
              @turn_active = false
              @cancel_requested = false
            end
          end
        end

        @state_mutex.synchronize { @worker_thread = thread if @turn_active }
        thread
      end

      def dispose!
        worker = nil
        already_disposed = @state_mutex.synchronize do
          next true if @disposed

          @disposed = true
          worker = @worker_thread
          false
        end
        return nil if already_disposed

        @approval_broker.cancel_all!
        @broadcaster.close
        cancel_turn
        worker.join(1.0) if worker && worker != Thread.current
        @context.dispose
        @runtime_manager.dispose!
        nil
      end

      private

      def validate_id!(value)
        return if ID_PATTERN.match?(value)

        raise ArgumentError, "Invalid session id '#{value}'. Allowed characters: letters, digits, underscores, hyphens."
      end

      def execute_turn(prompt, on_step:, model:, plan_only:)
        @turn_mutex.synchronize do
          active_provider, active_model = resolve_provider_and_model(prompt, model)
          history_snapshot = conversation_history

          loop_runner = Rubik::Orchestrator::Loop.new(
            provider: active_provider,
            tool_registry: @tool_registry,
            model: active_model,
            on_step: on_step,
            shell: @shell
          )

          result = loop_runner.run(
            prompt,
            model: active_model,
            plan_only: plan_only,
            conversation_history: history_snapshot
          )

          record_turn_history!(prompt, result)
          result
        end
      end

      def default_snapshot_dir
        File.join(Rubik::Platform.home_dir, ".rubik", "snapshots", "web-#{@id}")
      end

      def acquire_turn_slot!
        @state_mutex.synchronize do
          raise DisposedError, "Cannot run turn because session #{@id} is disposed." if @disposed
          raise TurnInProgressError, "Cannot start turn because a turn is already active for session #{@id}." if @turn_active

          @turn_active = true
          @cancel_requested = false
        end
      end

      def release_turn_slot!
        @state_mutex.synchronize { @turn_active = false }
      end

      def resolve_provider_and_model(prompt, requested_model)
        current_model, current_role = @state_mutex.synchronize { [@model, @role] }
        if @provider
          [@provider, requested_model || current_model]
        else
          routed = @llm_router.route(prompt: prompt, task_type: current_role)
          [routed[:provider], requested_model || current_model || routed[:model]]
        end
      end

      def record_turn_history!(prompt, result)
        assistant_text = extract_assistant_text(result)
        @state_mutex.synchronize do
          @conversation_history << { role: "user", content: prompt.to_s }
          @conversation_history << { role: "assistant", content: assistant_text } unless assistant_text.empty?
        end
      end

      def extract_assistant_text(result)
        return result.to_s unless result.is_a?(Hash)

        (result[:output] || result[:content] || result[:final_answer] || result[:text] || "").to_s
      end
    end
  end
end
