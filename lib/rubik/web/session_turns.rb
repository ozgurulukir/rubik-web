# frozen_string_literal: true

module Rubik
  module Web
    # Turn scheduling, cancellation, autonomous wakeups, and turn slot
    # synchronization for Session.
    module SessionTurns
      CANCEL_REASON = "Turn cancelled by user"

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

        drained = @subagent_notice_router.drain_pending_wake_notices!
        return nil if drained.empty?

        roster = @subagent_notice_router.format_wake_roster(drained)
        start_turn(autonomous_wake_prompt(roster), autonomous: true)
      rescue Session::TurnInProgressError
        @subagent_notice_router.requeue_pending_wake_notices(drained)
        nil
      rescue Session::DisposedError
        nil
      end

      # rubocop:disable-next Naming/PredicateMethod
      def cancel_turn
        token = nil
        active = @state_mutex.synchronize do
          next false unless @turn_active

          @cancel_requested = true
          token = @active_cancel_token
          true
        end
        # Cooperative cancellation: the loop observes the token between
        # steps, streaming chunks, and tool dispatches and raises
        # Rubik::Orchestrator::CancelledError itself — no Thread#raise
        # into the worker (which could interrupt mutex/IO mid-write).
        # Cancel the token first so its reason wins over any later cancel
        # (e.g. from Supervisor#cancel_owned), then drain the broker.
        token&.cancel!(CANCEL_REASON) if active
        @approval_broker&.cancel_all!
        return false unless active

        cancel_owned_subagents(token)
        true
      end

      def run_turn(prompt, on_step: nil, model: nil, plan_only: false)
        acquire_turn_slot!

        begin
          execute_turn(prompt, on_step: on_step, model: model, plan_only: plan_only)
        rescue Rubik::Orchestrator::CancelledError => e
          raise Session::TurnCancelledError, e.reason
        ensure
          release_turn_slot!
        end
      end

      def start_turn(prompt, model: nil, plan_only: false, autonomous: false)
        acquire_turn_slot!(autonomous: autonomous)
        # A real user turn settles pending wake debt: the injected notices
        # are already in history, so an autonomous echo would be redundant.
        @subagent_notice_router.clear_pending_wake_notices! unless autonomous

        thread = Thread.new do
          run_async_turn(prompt, model: model, plan_only: plan_only, autonomous: autonomous)
        ensure
          clear_turn_state!
          # Retry a wake refused while this turn was active (user turns
          # only — an autonomous turn must never chain into another).
          start_autonomous_notice_turn if !autonomous && @subagent_notice_router.pending_wake_notices?
        end

        register_worker_thread(thread)
        thread
      end

      private

      def autonomous_wake_prompt(roster)
        "[reactive subagent wake-up] Background subagent activity arrived while this conversation was idle " \
          "(#{roster}). Evaluate the <subagent_notifications> blocks in your conversation history: " \
          "answer blocking subagent questions via send_message with the matching in_reply_to, " \
          "extend the budget of paused-but-promising subagents (manage_subagents action: 'extend_budget'), " \
          "steer with send_message, retrieve finished results (manage_subagents action: 'wait'), " \
          "wrap up or kill stale work, or report outcomes to the user. The user did not type this " \
          "turn — it fired automatically. If nothing needs your attention, finish with a one-line status summary."
      end

      def run_async_turn(prompt, model:, plan_only:, autonomous: false)
        raise Session::TurnCancelledError if cancel_requested?

        @broadcaster.publish(
          event: "turn_started",
          data: { session_id: @id, prompt: prompt.to_s, plan_only: plan_only, autonomous: autonomous }
        )

        result = execute_turn(
          prompt,
          on_step: lambda { |ev|
            # The loop emits :turn_cancelled before raising CancelledError;
            # the rescue below publishes the canonical SSE event (with the
            # reason), so skip the duplicate here.
            next if ev.is_a?(Hash) && (ev[:type] || ev["type"]).to_s == "turn_cancelled"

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
      rescue Rubik::Orchestrator::CancelledError => e
        @broadcaster.publish(event: "turn_cancelled", data: { session_id: @id, reason: e.reason })
      rescue Session::TurnCancelledError
        @broadcaster.publish(event: "turn_cancelled", data: { session_id: @id, reason: CANCEL_REASON })
      rescue => e
        publish_turn_failure(e)
      end

      def publish_turn_failure(error)
        if cancel_requested?
          @broadcaster.publish(event: "turn_cancelled", data: { session_id: @id, reason: CANCEL_REASON })
        else
          @broadcaster.publish(
            event: "turn_error",
            data: { session_id: @id, error: error.class.name, message: sanitize_error_message(error) }
          )
        end
      end

      def register_worker_thread(thread)
        disposed = @state_mutex.synchronize do
          @worker_thread = thread if @turn_active
          @disposed
        end
        return unless disposed

        cancel_turn
        thread.join(1.0) if thread != Thread.current
      end

      def clear_turn_state!
        @state_mutex.synchronize do
          @worker_thread = nil
          @turn_active = false
          @autonomous_turn = false
          @cancel_requested = false
          @active_cancel_token = nil
        end
      end

      def acquire_turn_slot!(autonomous: false)
        @state_mutex.synchronize do
          raise Session::DisposedError, "Cannot run turn because session #{@id} is disposed." if @disposed
          raise Session::TurnInProgressError, "Cannot start turn because a turn is already active for session #{@id}." if @turn_active

          @turn_active = true
          @autonomous_turn = autonomous
          @cancel_requested = false
        end
      end

      def release_turn_slot!
        @state_mutex.synchronize do
          @turn_active = false
          @autonomous_turn = false
          @cancel_requested = false
          @active_cancel_token = nil
        end
      end
    end
  end
end
