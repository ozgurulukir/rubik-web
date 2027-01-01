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
        wrapped_on_step = lambda do |ev|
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
          merge_pre_loop_notices_into!(history_snapshot)
          loop_started = true
          result = run_loop_with_cleanup(
            loop_runner, goal_text,
            model: active_model, plan_only: false,
            history: history_snapshot, token: token,
            autonomous: false, goal_mode: true
          )
          if result.is_a?(Hash)
            observe_goal_usage(result[:tokens])
            observe_goal_usage(result[:loop_instance].total_tokens) if result[:loop_instance].respond_to?(:total_tokens)
          end
          result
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
        usage_changed = observe_goal_usage(event[:tokens])
        active_loop = @state_mutex.synchronize { @active_loop }
        usage_changed |= observe_goal_usage(active_loop.total_tokens) if active_loop.respond_to?(:total_tokens)

        event_type = (event[:type] || event["type"]).to_s
        case event_type
        when "thinking"
          publish_goal_progress!(goal_state)
        when "tool_call", "tool_result"
          publish_goal_ledger_update!(goal_state) if (event[:tool] || event["tool"]).to_s == "update_goal_ledger"
        end
        publish_goal_progress!(goal_state) if usage_changed && event_type != "thinking"
      end

      # Cumulative token usage arrives through on_step :tool_result events and
      # Loop#total_tokens (public reader), never through GoalState#update_steps.
      # Merge monotonic maxima so a step without usage cannot regress the total.
      def observe_goal_usage(tokens)
        return nil unless tokens.is_a?(Hash)

        merged = merge_goal_usage(@goal_usage, tokens)
        return nil if merged == @goal_usage

        @goal_usage = merged
      end

      def merge_goal_usage(*sources)
        total = { input: 0, output: 0 }
        sources.each do |source|
          next unless source.is_a?(Hash)

          total[:input] = [total[:input], (source[:input] || source["input"]).to_i].max
          total[:output] = [total[:output], (source[:output] || source["output"]).to_i].max
        end
        total
      end

      def goal_terminal_tokens(extra = nil)
        state = @state_mutex.synchronize { @active_goal_state }
        state_tokens = state ? state.snapshot[:tokens] : nil
        merge_goal_usage(state_tokens, @goal_usage, extra)
      end

      # GoalState#stop! has no tokens: keyword; restore_counters! is the public
      # writer for persisting usage on stopped/cancelled terminal states.
      def restore_goal_tokens!(goal_state, tokens)
        return unless tokens && goal_state.respond_to?(:restore_counters!)
        return unless tokens[:input].positive? || tokens[:output].positive?

        snap = goal_state.snapshot
        goal_state.restore_counters!(
          steps: snap[:steps], max_steps: snap[:max_steps], extensions: snap[:extensions], tokens: tokens
        )
      end
    end
  end
end
