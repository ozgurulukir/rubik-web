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

      def active_loop
        @state_mutex.synchronize { @active_loop }
      end

      def autonomous_turn?
        @state_mutex.synchronize { @autonomous_turn }
      end

      # Idle-path notice delivery: merge the normalized notice block into
      # conversation history so the maestro sees it on the next turn even
      # when no wake fires (REPL inject parity).
      def inject_notice_into_history(notice)
        xml = Rubik::SubagentContract::Notices.history_block([notice])
        @state_mutex.synchronize do
          Rubik::Text::ConversationRows.append_notice!(@conversation_history, xml)
        end
      end

      # Autonomous wake turn for pending subagent notices. The synthetic
      # prompt is never recorded as a user turn (see record_turn_history!);
      # the injected <subagent_notifications> rows carry the context.
      def start_autonomous_notice_turn
        return nil if disposed? || autonomous_turn? || turn_active?

        roster = @subagent_notice_router.pending_wake_roster
        return nil if roster.empty?

        prompt = "[reactive subagent wake-up] Background subagent activity arrived while this conversation was idle " \
                 "(#{roster}). Evaluate the <subagent_notifications> blocks in your conversation history: " \
                 "answer blocking subagent questions via send_message with the matching in_reply_to, " \
                 "extend the budget of paused-but-promising subagents (manage_subagents action: 'extend_budget'), " \
                 "steer with send_message, retrieve finished results (manage_subagents action: 'wait'), " \
                 "wrap up or kill stale work, or report outcomes to the user. The user did not type this " \
                 "turn — it fired automatically. If nothing needs your attention, finish with a one-line status summary."
        thread = start_turn(prompt, autonomous: true)
        @subagent_notice_router.clear_pending_wake_notices!
        thread
      rescue TurnInProgressError, DisposedError
        nil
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

      def start_turn(prompt, model: nil, plan_only: false, autonomous: false)
        acquire_turn_slot!
        # A real user turn settles pending wake debt: the injected notices
        # are already in history, so an autonomous echo would be redundant.
        @subagent_notice_router.clear_pending_wake_notices! unless autonomous

        thread = Thread.new do
          run_async_turn(prompt, model: model, plan_only: plan_only, autonomous: autonomous)
        ensure
          clear_turn_state!
          @state_mutex.synchronize { @autonomous_turn = false }
          # Retry a wake refused while this turn was active (user turns
          # only — an autonomous turn must never chain into another).
          start_autonomous_notice_turn if !autonomous && @subagent_notice_router.pending_wake_notices?
        end

        register_worker_thread(thread)
        thread
      end

      private

      def run_async_turn(prompt, model:, plan_only:, autonomous: false)
        @state_mutex.synchronize { @autonomous_turn = true } if autonomous
        raise Session::TurnCancelledError if cancel_requested?

        @broadcaster.publish(
          event: "turn_started",
          data: { session_id: @id, prompt: prompt.to_s, plan_only: plan_only, autonomous: autonomous }
        )

        result = execute_turn(
          prompt,
          on_step: lambda { |ev|
            raise Session::TurnCancelledError if cancel_requested?

            @broadcaster.publish(normalize_step_event(ev))
          },
          model: model,
          plan_only: plan_only,
          autonomous: autonomous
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

      def execute_turn(prompt, on_step:, model:, plan_only:, autonomous: false)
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
          @state_mutex.synchronize { @active_loop = loop_runner }

          begin
            result = loop_runner.run(
              prompt,
              model: active_model,
              plan_only: plan_only,
              conversation_history: history_snapshot
            )
          ensure
            # Notices enqueued after the final step never drain inside the
            # loop; deliver them into history before releasing the loop.
            @subagent_notice_router.deliver_stranded(loop_runner, arm_wake: !autonomous)
            @state_mutex.synchronize { @active_loop = nil if @active_loop.equal?(loop_runner) }
          end

          record_turn_history!(prompt, result, autonomous: autonomous)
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

      def record_turn_history!(prompt, result, autonomous: false)
        assistant_text = extract_assistant_text(result)
        # An autonomous wake prompt is synthetic: never record it as a user
        # turn (transcript or in-memory history). The injected notice rows
        # already carry the context; only the reply is real.
        @recorder.record_user_turn(prompt.to_s) unless autonomous
        @recorder.record_assistant_response(assistant_text) unless assistant_text.empty?
        @state_mutex.synchronize do
          @conversation_history << { role: "user", content: prompt.to_s } unless autonomous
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
