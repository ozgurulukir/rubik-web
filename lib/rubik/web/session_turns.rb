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
      # prompt is never recorded as a user turn (see execute_turn);
      # the injected <subagent_notifications> rows carry the context.
      def start_autonomous_notice_turn
        drained = nil
        @state_mutex.synchronize do
          return nil if @disposed || @autonomous_turn || @turn_active

          # Drain the wake queue and claim the turn slot in one critical
          # section. A second concurrent drain then observes the claimed slot
          # and leaves its notices queued for the successor wake instead of
          # requeueing a batch that no worker is scheduled to consume.
          drained = @subagent_notice_router.drain_pending_wake_notices!
          return nil if drained.empty?

          acquire_turn_slot_locked!(autonomous: true)
        end

        roster = @subagent_notice_router.format_wake_roster(drained)
        launch_turn_thread(autonomous_wake_prompt(roster), autonomous: true)
      rescue Session::TurnInProgressError, Session::DisposedError, ThreadError
        @subagent_notice_router.requeue_pending_wake_notices(drained)
        nil
      end

      # rubocop:disable-next Naming/PredicateMethod
      def cancel_turn
        token = nil
        cancelled = @state_mutex.synchronize do
          # A terminal outcome already claimed by the turn worker cannot be
          # revoked: acknowledging a cancel here would emit turn_cancelled
          # after TURN_FINISHED / goal_completed and contradict the client.
          next false unless @turn_active && !@finalizing_turn

          @cancel_requested = true
          token = @active_cancel_token
          # TaskCancellation is a leaf (no callbacks), so cancelling under
          # @state_mutex is deadlock-free and closes the window where a
          # worker sees @cancel_requested == false after token.cancelled?.
          token&.cancel!(CANCEL_REASON)
          # Drain the broker only when a turn is actually being cancelled,
          # inside the same lock so an idle /cancel cannot cancel background
          # approvals and a turn finishing before the drain cannot let a new
          # approval slip through.
          @approval_broker&.cancel_all!
          true
        end
        return false unless cancelled

        # Cooperative cancellation: the loop observes the token between
        # steps, streaming chunks, and tool dispatches and raises
        # Rubik::Orchestrator::CancelledError itself — no Thread#raise
        # into the worker (which could interrupt mutex/IO mid-write).
        cancel_owned_subagents(token)
        true
      end

      def run_turn(prompt, on_step: nil, model: nil, plan_only: false)
        acquire_turn_slot!
        autonomous = autonomous_turn?

        begin
          execute_turn(prompt, on_step: on_step, model: model, plan_only: plan_only)
        rescue Rubik::Orchestrator::CancelledError => e
          raise Session::TurnCancelledError, e.reason
        ensure
          release_turn_slot!
          # Stranded notices were queued while @turn_active was still true,
          # so retry the wake now that the slot is free (fix #6).
          start_autonomous_notice_turn if !autonomous && @subagent_notice_router.pending_wake_notices?
        end
      end

      def start_turn(prompt, model: nil, plan_only: false, autonomous: false)
        acquire_turn_slot!(autonomous: autonomous)
        launch_turn_thread(prompt, model: model, plan_only: plan_only, autonomous: autonomous)
      end

      private

      # Atomically claims the terminal outcome of an active turn after reply
      # recording (separately serialized via @state_mutex in
      # record_assistant_reply!) and before root-turn chronicling or
      # completion-time auto-apply. Returns false when cancellation already
      # won, so the caller must take the cancelled terminal path; returns true
      # once the outcome is claimed, which makes cancel_turn refuse subsequent
      # cancellation attempts.
      def claim_turn_finalization!
        @state_mutex.synchronize do
          return false if @cancel_requested

          @finalizing_turn = true
          true
        end
      end

      # Spawns the worker for a turn whose slot has already been claimed.
      def launch_turn_thread(prompt, model: nil, plan_only: false, autonomous: false)
        committed = false
        begin
          # A real user turn settles pending wake debt: the injected notices
          # are already in history, so an autonomous echo would be redundant.
          @subagent_notice_router.clear_pending_wake_notices! unless autonomous

          thread = Thread.new do
            # Self-register before any turn work so dispose! can always find
            # and join this worker, even if cancellation races ahead of it.
            register_worker_thread(Thread.current)
            run_async_turn(prompt, model: model, plan_only: plan_only, autonomous: autonomous)
          ensure
            clear_turn_state!
            # Retry a wake whose notice landed after the wake drain (or while
            # this turn was active). An autonomous wake only chains when real
            # debt remains, so notices are never left waiting for a user turn.
            start_autonomous_notice_turn if @subagent_notice_router.pending_wake_notices?
          end

          committed = true
          thread
        ensure
          release_turn_slot! unless committed
        end
      end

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
          data: { session_id: @id, prompt: PayloadSanitizer.redact_text(prompt.to_s), plan_only: plan_only, autonomous: autonomous }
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
          data: { session_id: @id, output: PayloadSanitizer.redact_text(extract_assistant_text(result)) }
        )
      rescue Rubik::Orchestrator::CancelledError => e
        @broadcaster.publish(event: "turn_cancelled", data: { session_id: @id, reason: PayloadSanitizer.redact_text(e.reason.to_s) })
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

      # Registration is synchronized with dispose! through @state_mutex:
      # dispose! waits for @turn_active to clear and then joins @worker_thread,
      # so no join can happen after runtime disposal.
      def register_worker_thread(thread)
        @state_mutex.synchronize do
          @worker_thread = thread
          @state_cv.broadcast
        end
      end

      def clear_turn_state!
        @state_mutex.synchronize do
          @turn_active = false
          @autonomous_turn = false
          @cancel_requested = false
          @finalizing_turn = false
          @active_cancel_token = nil
          @state_cv.broadcast
        end
      end

      def acquire_turn_slot!(autonomous: false)
        @state_mutex.synchronize { acquire_turn_slot_locked!(autonomous: autonomous) }
      end

      # Caller must hold @state_mutex.
      def acquire_turn_slot_locked!(autonomous: false)
        raise Session::DisposedError, "Cannot run turn because session #{@id} is disposed." if @disposed
        raise Session::TurnInProgressError, "Cannot start turn because a turn is already active for session #{@id}." if @turn_active

        @worker_thread = nil
        @turn_active = true
        @autonomous_turn = autonomous
        @cancel_requested = false
        @finalizing_turn = false
      end

      def release_turn_slot!
        @state_mutex.synchronize do
          @turn_active = false
          @autonomous_turn = false
          @cancel_requested = false
          @finalizing_turn = false
          @active_cancel_token = nil
          @state_cv.broadcast
        end
      end
    end
  end
end
