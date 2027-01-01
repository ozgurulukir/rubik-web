# frozen_string_literal: true

require_relative "session_goal_events"
require_relative "session_goal_execution"

module Rubik
  module Web
    # Asynchronous goal-mode execution for Session. Runs Loop#run(goal_mode: true)
    # on a dedicated worker thread with cooperative cancellation, wires rubik's
    # UI-agnostic GOAL_STATE / GOAL_LEDGER coeffects for the run's duration, and
    # streams sanitized progress over the session broadcaster.
    module SessionGoals
      include SessionGoalEvents
      include SessionGoalExecution

      DEFAULT_GOAL_MAX_STEPS = 100

      def goal_active?
        @state_mutex.synchronize { @goal_active == true }
      end

      def goal_snapshot
        state = @state_mutex.synchronize { @active_goal_state }
        return nil unless state

        PayloadSanitizer.sanitize(state.snapshot)
      end

      # Returns the worker thread immediately so Puma request threads never
      # block on the LLM. Enforces the same single-active-turn slot as turns.
      def start_goal(goal_text, model: nil, steps: nil)
        goal = goal_text.to_s
        raise ArgumentError, "Goal cannot be blank" if goal.strip.empty?

        goal_steps = normalize_goal_steps(steps)
        acquire_turn_slot!
        @state_mutex.synchronize do
          @goal_active = true
          @goal_usage = { input: 0, output: 0 }
        end
        committed = false
        begin
          thread = Thread.new do
            register_worker_thread(Thread.current)
            run_async_goal(goal, model: model, steps: goal_steps)
          ensure
            clear_goal_state!
            clear_turn_state!
            start_autonomous_notice_turn if @subagent_notice_router.pending_wake_notices?
          end
          committed = true
          thread
        ensure
          unless committed
            clear_goal_state!
            release_turn_slot!
          end
        end
      end

      private

      def normalize_goal_steps(steps)
        return goal_max_steps if steps.nil? || steps.to_s.strip.empty?

        value = Integer(steps.to_s.strip, 10)
        raise ArgumentError, "Goal steps must be a positive integer" unless value.positive? && value <= 10_000

        value
      rescue ArgumentError, TypeError
        raise ArgumentError, "Goal steps must be a positive integer"
      end

      def goal_max_steps
        Rubik::Config.get(@config, "agent.goal_max_steps", DEFAULT_GOAL_MAX_STEPS).to_i.clamp(1, 10_000)
      end

      def clear_goal_state!
        @state_mutex.synchronize do
          @goal_active = false
          @active_goal_state = nil
          @state_cv.broadcast
        end
      end

      def run_async_goal(goal_text, model:, steps:)
        goal_state = nil
        goal_ledger = nil

        begin
          goal_state = Rubik::Orchestrator::GoalState.new(event_bus: @event_bus)
          goal_state.start!(goal_text, steps)
          @state_mutex.synchronize { @active_goal_state = goal_state }

          raise Session::TurnCancelledError if cancel_requested?

          goal_ledger = install_goal_coeffects!(goal_text, goal_state)
          compact_history_window!(apply_plan: true)
          record_goal_prompt!(goal_text)
          compact_history_window!(apply_plan: false)
          publish_goal_started!(
            goal_text, steps: steps, ledger_enabled: !goal_ledger.nil?, contract: goal_apply_contract
          )
          @broadcaster.publish(
            event: "turn_started",
            data: { session_id: @id, prompt: PayloadSanitizer.redact_text(goal_text), goal_mode: true }
          )

          result = execute_goal_loop(goal_text, model: model, steps: steps, goal_state: goal_state)
          finish_goal_run!(result, goal_state: goal_state, goal_ledger: goal_ledger)
        rescue Rubik::Orchestrator::CancelledError => e
          finalize_goal_terminal!(goal_state, goal_ledger, :stopped, e.reason) if goal_state
          publish_goal_cancelled!(e.reason, max_steps: steps)
        rescue Session::TurnCancelledError
          reason = SessionTurns::CANCEL_REASON
          finalize_goal_terminal!(goal_state, goal_ledger, :stopped, reason) if goal_state
          publish_goal_cancelled!(reason, max_steps: steps)
        rescue => e
          message = sanitize_error_message(e)
          finalize_goal_terminal!(goal_state, goal_ledger, :failed, message) if goal_state
          publish_goal_failed!(message, max_steps: steps)
          @state_mutex.synchronize { @active_goal_state = nil if @active_goal_state.equal?(goal_state) }
        ensure
          revoke_goal_ledger!(goal_ledger)
        end
      end

      def install_goal_coeffects!(goal_text, goal_state)
        provide_goal_coeffect!(Rubik::Coeffects::GOAL_STATE, goal_state)
        return nil unless Rubik::Orchestrator::GoalLedger::Ledger.enabled?(@config)

        ctx = @runtime_manager.context
        ledger = Rubik::Orchestrator::GoalLedger::Ledger.create!(
          goal_text: goal_text,
          config: @config,
          store: Rubik::Coeffects.get(ctx, Rubik::Coeffects::STORAGE_STORE),
          dmesg: Rubik::Coeffects.get(ctx, Rubik::Coeffects::DMESG),
          event_bus: @event_bus
        )
        provide_goal_coeffect!(Rubik::Coeffects::GOAL_LEDGER, ledger)
        goal_state.ledger_id = ledger.snapshot[:storage_id]
        ledger
      end

      def provide_goal_coeffect!(key, service)
        @runtime_manager.provide(key, service)
      rescue Rubik::Runtime::ContextDisposedError
        # Disposal won a race past the worker join timeout; the context is
        # already draining its services, so there is nothing left to provide.
        nil
      end

      def revoke_goal_ledger!(goal_ledger)
        return unless goal_ledger

        current = Rubik::Coeffects.get(@runtime_manager.context, Rubik::Coeffects::GOAL_LEDGER)
        @runtime_manager.unprovide(Rubik::Coeffects::GOAL_LEDGER) if current.equal?(goal_ledger)
      rescue Rubik::Runtime::ContextDisposedError
        nil
      end

      def record_goal_prompt!(goal_text)
        @recorder&.record_user_turn("!goal #{goal_text}")
        @state_mutex.synchronize { @conversation_history << { role: "user", content: "Goal: #{goal_text}" } }
      end

      def finish_goal_run!(result, goal_state:, goal_ledger:)
        result_tokens = result.is_a?(Hash) ? result[:tokens] : nil
        if cancel_requested? || (result.is_a?(Hash) && result[:reason] == :cancelled)
          reason = SessionTurns::CANCEL_REASON
          finalize_goal_terminal!(goal_state, goal_ledger, :stopped, reason, tokens: result_tokens)
          publish_goal_cancelled!(reason)
          return
        end

        # Claim the terminal outcome before goal status publication or
        # completion auto-apply. Cancels before this point take the cancelled
        # path; cancels after are refused by cancel_turn so goal_cancelled and
        # goal_completed never contradict each other.
        raise Rubik::Orchestrator::CancelledError, SessionTurns::CANCEL_REASON unless claim_turn_finalization!

        if result.is_a?(Hash) && result[:ok]
          complete_goal_run!(result, goal_state: goal_state, goal_ledger: goal_ledger)
        else
          reason = result.is_a?(Hash) ? result[:error].to_s : result.to_s
          reason = "Goal did not complete" if reason.strip.empty?
          finalize_goal_terminal!(goal_state, goal_ledger, :failed, reason, tokens: result_tokens)
          publish_goal_failed!(reason)
          record_terminal_reply!("[Goal failed: #{PayloadSanitizer.error_message_for(reason)}]")
        end
      end

      def complete_goal_run!(result, goal_state:, goal_ledger:)
        active = active_goal_subagents
        if active != :disposed && active.positive?
          reason = "Goal loop concluded with #{active} active subagent(s) still running — not marked complete"
          finalize_goal_terminal!(goal_state, goal_ledger, :stopped, reason)
          publish_goal_completed!(status: "stopped", reason: reason)
          record_terminal_reply!("[Goal stopped: #{reason}]")
          return
        end

        output = extract_assistant_text(result)
        contract = goal_apply_contract
        warning = Rubik::Buffer::ApplyContract.unapplied_goal_warning(contract[:dirty_files]) if contract[:unapplied_edits_blocked]
        finalize_goal_terminal!(goal_state, goal_ledger, :completed, output, tokens: result[:tokens])
        publish_goal_completed!(status: "completed", output: output, warning: warning)
        recorded = record_terminal_reply!(output)
        apply_auto_apply_on_finish! if recorded
      end

      # A cancel racing the terminal publication must not turn an already
      # emitted goal_completed into a contradictory goal_cancelled event.
      # Returns whether the reply was recorded so completion auto-apply is
      # skipped when a late cancellation interrupted it.
      def record_terminal_reply!(text)
        record_assistant_reply!({ output: text })
        true
      rescue Rubik::Orchestrator::CancelledError
        false
      end

      def active_goal_subagents
        supervisor = Rubik::Coeffects.get(@runtime_manager.context, Rubik::Coeffects::SUBAGENT_SUPERVISOR)
        return supervisor.dispatched_count.to_i if supervisor.respond_to?(:dispatched_count)

        supervisor&.active_count.to_i
      rescue Rubik::Runtime::ContextDisposedError
        # Context teardown won the race with the terminal status check; no
        # supervisor count is available, so do not fabricate an active count
        # that would mislabel a completed goal as stopped.
        :disposed
      rescue StandardError
        # Fail conservative: an unreadable supervisor must not produce a false
        # "Goal Achieved" while units are still running.
        1
      end

      def finalize_goal_terminal!(goal_state, goal_ledger, status, reason, tokens: nil)
        merged_tokens = goal_terminal_tokens(tokens)
        case status
        when :completed then goal_state.complete!(reason, tokens: merged_tokens)
        when :failed then goal_state.fail!(reason, tokens: merged_tokens)
        else
          goal_state.stop!(reason)
          restore_goal_tokens!(goal_state, merged_tokens)
        end
        finalize_goal_ledger!(goal_ledger, goal_state, status)
        revoke_goal_ledger!(goal_ledger)
      end

      def finalize_goal_ledger!(goal_ledger, goal_state, status)
        return unless goal_ledger

        goal_ledger.finalize!(status)
        goal_state.ledger_id = goal_ledger.snapshot[:storage_id]
      end
    end
  end
end
