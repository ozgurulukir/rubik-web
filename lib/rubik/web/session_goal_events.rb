# frozen_string_literal: true

module Rubik
  module Web
    # Sanitized SSE publishing for asynchronous goal runs. Kept separate from
    # SessionGoals so event shaping and lifecycle orchestration stay cohesive.
    module SessionGoalEvents
      private

      def publish_goal_started!(goal_text, steps:, ledger_enabled:, contract: {})
        staged_only = contract[:model_can_apply] == false
        data = {
          goal: goal_text, max_steps: steps, ledger_enabled: ledger_enabled,
          model_can_apply: contract.fetch(:model_can_apply, true), staged_only: staged_only
        }
        if staged_only
          data[:warning] = PartialPresenters.goal_mode_title(
            model_can_apply: false, model_apply_forbidden: @config_forbids_model_apply == true
          )
        end
        publish_goal_sse("goal_started", **data)
      end

      def publish_goal_progress!(goal_state)
        snap = goal_state.snapshot
        publish_goal_sse(
          "goal_progress",
          status: snap[:status].to_s, steps: snap[:steps], max_steps: snap[:max_steps],
          extensions: snap[:extensions], usage: snap[:tokens]
        )
      end

      def publish_goal_ledger_update!(goal_state)
        ledger = Rubik::Coeffects.get(@runtime_manager.context, Rubik::Coeffects::GOAL_LEDGER)
        return unless ledger

        snap = ledger.snapshot
        goal_state.ledger_id = snap[:storage_id]
        publish_goal_sse(
          "goal_ledger_updated",
          rev: snap[:rev], finalized: snap[:finalized], ledger_id: snap[:storage_id]
        )
      end

      def publish_goal_completed!(status:, output: "", reason: "", warning: nil)
        snap = goal_snapshot || {}
        data = {
          status: status, steps: snap[:steps], max_steps: snap[:max_steps],
          output: output, reason: reason
        }
        data[:warning] = warning if warning && !warning.empty?
        publish_goal_sse("goal_completed", **data)
        @broadcaster.publish(
          event: "turn_completed",
          data: { session_id: @id, output: PayloadSanitizer.redact_text(output.to_s) }
        )
      end

      def publish_goal_cancelled!(reason)
        publish_goal_sse("goal_cancelled", reason: reason)
        @broadcaster.publish(
          event: "turn_cancelled",
          data: { session_id: @id, reason: PayloadSanitizer.redact_text(reason.to_s) }
        )
      end

      def publish_goal_failed!(reason)
        message = PayloadSanitizer.error_message_for(reason)
        publish_goal_sse("goal_failed", reason: message)
        @broadcaster.publish(
          event: "turn_error",
          data: { session_id: @id, error: "GoalFailed", message: message }
        )
      end

      def publish_goal_sse(event_name, **data)
        @broadcaster.publish(event: event_name, data: PayloadSanitizer.sanitize(data).merge(session_id: @id))
      end
    end
  end
end
