# frozen_string_literal: true

module Rubik
  module Web
    # Goal-shaped Loop construction, :goal task-type routing, and per-step
    # progress/ledger tracking for asynchronous goal runs.
    module SessionGoalExecution
      private

      def resolve_goal_provider_and_model(goal_text, requested_model)
        if @provider
          [@provider, requested_model || active_model, {}]
        else
          routed = @llm_router.route(task_type: :goal, prompt: goal_text)
          [
            routed[:provider],
            requested_model || active_model || routed[:model],
            { context_limit: routed[:context_limit], max_output_tokens: routed[:max_output_tokens] }
          ]
        end
      end

      def execute_goal_loop(goal_text, model:, steps:, goal_state:)
        active_provider, active_model, routing = resolve_goal_provider_and_model(goal_text, model)
        token = register_turn_cancel_token
        activate_loop = nil
        wrapped_on_step = lambda do |ev|
          activate_loop&.call
          record_step_event!(ev)
          track_goal_step!(ev, goal_state)
          next if ev.is_a?(Hash) && (ev[:type] || ev["type"]).to_s == "turn_cancelled"

          @broadcaster.publish(normalize_step_event(ev))
        end
        history_snapshot = begin_pre_loop_notice_capture!
        loop_started = false
        begin
          loop_runner = build_loop_runner(
            active_provider, active_model, wrapped_on_step,
            max_steps: steps,
            warn_at_ratio: Rubik::Config.get(@config, "agent.warn_at_ratio", 0.75).to_f,
            **routing
          )
          activate_loop = once_activate_loop_callback(loop_runner)
          merge_pre_loop_notices_into!(history_snapshot)
          loop_started = true
          run_loop_with_cleanup(
            loop_runner, goal_text,
            model: active_model, plan_only: false,
            history: history_snapshot, token: token,
            autonomous: false, goal_mode: true
          )
        ensure
          # run_loop_with_cleanup revokes the token itself; only mop up when
          # setup failed before it ran (issue #54).
          revoke_cancel_token!(token) unless loop_started
          flush_pre_loop_notices!(arm_wake: true)
        end
      end

      def track_goal_step!(event, goal_state)
        return unless event.is_a?(Hash)

        goal_state.update_steps(event[:step], event[:max_steps]) if event[:step].is_a?(Integer)
        case (event[:type] || event["type"]).to_s
        when "thinking"
          publish_goal_progress!(goal_state)
        when "tool_call", "tool_result"
          publish_goal_ledger_update!(goal_state) if (event[:tool] || event["tool"]).to_s == "update_goal_ledger"
        end
      end
    end
  end
end
