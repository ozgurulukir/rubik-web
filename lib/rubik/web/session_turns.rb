# frozen_string_literal: true

module Rubik
  module Web
    # Turn execution, cancellation, and conversation history helpers for Session.
    module SessionTurns
      def turn_active?
        @state_mutex.synchronize { @turn_active }
      end

      def cancel_requested?
        @state_mutex.synchronize { @cancel_requested }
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

        interrupt_worker(worker)
        true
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
          run_async_turn(prompt, model: model, plan_only: plan_only)
        ensure
          clear_turn_state!
        end

        register_worker_thread(thread)
        thread
      end

      private

      def run_async_turn(prompt, model:, plan_only:)
        raise Session::TurnCancelledError if cancel_requested?

        @broadcaster.publish(
          event: "turn_started",
          data: { session_id: @id, prompt: prompt.to_s, plan_only: plan_only }
        )

        result = execute_turn(
          prompt,
          on_step: lambda { |ev|
            raise Session::TurnCancelledError if cancel_requested?

            @broadcaster.publish(normalize_step_event(ev))
          },
          model: model,
          plan_only: plan_only
        )

        raise Session::TurnCancelledError if cancel_requested?

        @broadcaster.publish(
          event: "turn_completed",
          data: { session_id: @id, output: extract_assistant_text(result) }
        )
      rescue Session::TurnCancelledError
        @broadcaster.publish(event: "turn_cancelled", data: { session_id: @id })
      rescue => e
        publish_turn_failure(e)
      end

      def publish_turn_failure(error)
        if cancel_requested?
          @broadcaster.publish(event: "turn_cancelled", data: { session_id: @id })
        else
          @broadcaster.publish(
            event: "turn_error",
            data: { session_id: @id, error: error.class.name, message: sanitize_error_message(error) }
          )
        end
      end

      def register_worker_thread(thread)
        should_interrupt = @state_mutex.synchronize do
          if @turn_active
            @worker_thread = thread
            @cancel_requested
          else
            false
          end
        end
        interrupt_worker(thread) if should_interrupt
      end

      def interrupt_worker(worker)
        worker.raise(Session::TurnCancelledError, "Turn cancelled by user") if worker&.alive? && worker != Thread.current
      end

      def clear_turn_state!
        Thread.handle_interrupt(Session::TurnCancelledError => :never) do
          @state_mutex.synchronize do
            @worker_thread = nil
            @turn_active = false
            @cancel_requested = false
          end
        end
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

      def acquire_turn_slot!
        @state_mutex.synchronize do
          raise Session::DisposedError, "Cannot run turn because session #{@id} is disposed." if @disposed
          raise Session::TurnInProgressError, "Cannot start turn because a turn is already active for session #{@id}." if @turn_active

          @turn_active = true
          @cancel_requested = false
        end
      end

      def release_turn_slot!
        @state_mutex.synchronize do
          @turn_active = false
          @cancel_requested = false
        end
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
        @recorder.record_user_turn(prompt.to_s)
        @recorder.record_assistant_response(assistant_text) unless assistant_text.empty?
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
