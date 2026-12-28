# frozen_string_literal: true

module Rubik
  module Web
    # Sanitized SSE publishing for asynchronous goal runs. Kept separate from
    # SessionGoals so event shaping and lifecycle orchestration stay cohesive.
    module SessionGoalEvents
      private

      def publish_goal_started!(goal_text, steps:, ledger_enabled:)
        publish_goal_sse(
          "goal_started",
          goal: goal_text, max_steps: steps, ledger_enabled: ledger_enabled
        )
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

      def publish_goal_completed!(status:, output: "", reason: "")
        snap = goal_snapshot || {}
        publish_goal_sse(
          "goal_completed",
          status: status, steps: snap[:steps], max_steps: snap[:max_steps],
          output: output, reason: reason
        )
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
        publish_goal_sse("goal_failed", reason: reason)
        @broadcaster.publish(
          event: "turn_error",
          data: { session_id: @id, error: "GoalFailed", message: PayloadSanitizer.redact_text(reason.to_s)[0, 300] }
        )
      end

      def publish_goal_sse(event_name, **data)
        @broadcaster.publish(event: event_name, data: PayloadSanitizer.sanitize(data.merge(session_id: @id)))
      end
    end
  end
end
