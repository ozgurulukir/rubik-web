# frozen_string_literal: true

module Rubik
  module Web
    # Turn loop execution, cooperative cancellation wiring, and history
    # recording helpers for Session.
    module SessionTurnExecution
      private

      def execute_turn(prompt, on_step:, model:, plan_only:, autonomous: false)
        @turn_mutex.synchronize do
          return execute_bang_turn(prompt) if !autonomous && bang_command_input?(prompt)

          active_provider, active_model = resolve_provider_and_model(prompt, model)
          # Compact prior turns before recording the current prompt so the
          # history passed to Loop#run never duplicates the prompt.
          compact_history_window!(apply_plan: true)
          history_snapshot = begin_pre_loop_notice_capture!
          token = nil
          result = begin
            # Record the user prompt up front so a refresh, cancel, or failure
            # mid-turn still shows the prompt in the transcript.
            record_user_prompt!(prompt) unless autonomous
            compact_history_window!(apply_plan: false)
            token = register_turn_cancel_token
            wrapped_on_step = lambda do |ev|
              record_step_event!(ev)
              on_step&.call(ev)
            end
            loop_runner = build_loop_runner(active_provider, active_model, wrapped_on_step)
            merge_pre_loop_notices_into!(history_snapshot)

            run_loop_with_cleanup(
              loop_runner, prompt,
              model: active_model, plan_only: plan_only,
              history: history_snapshot, token: token, autonomous: autonomous
            )
          ensure
            revoke_cancel_token!(token) if token
            flush_pre_loop_notices!(arm_wake: !autonomous)
          end

          record_assistant_reply!(result)
          # Claim the terminal outcome before root-turn chronicling or flushing
          # staged edits to disk. A cancel before this claim takes the
          # cancelled path; a cancel after is refused by cancel_turn so the
          # client never sees turn_cancelled alongside TURN_FINISHED and an
          # auto-applied workspace.
          raise Rubik::Orchestrator::CancelledError, SessionTurns::CANCEL_REASON unless claim_turn_finalization!

          emit_turn_finished!(prompt: prompt, result: result)
          apply_auto_apply_on_finish! unless plan_only
          result
        end
      end

      # Called under @turn_mutex after the turn completes. Auto-apply is
      # opt-in per session; failures never turn a completed turn into an error.
      def apply_auto_apply_on_finish!
        return if cancel_requested?
        return unless auto_apply_allowed?(:finish)

        BufferService.new(self).auto_apply_under_lock(:finish)
      rescue StandardError => e
        log_web_warn("auto-apply on turn finish failed for session #{@id}", e)
        @broadcaster.publish(
          event: "auto_apply_failed",
          data: { session_id: @id, reason: "finish", message: sanitize_error_message(e) }
        )
      end

      # Per-turn cooperative cancellation token: published into the session
      # context so subagents spawned by this turn inherit it (the turn owns
      # them), and handed to Loop#run so the loop stops between steps,
      # chunks, and tool dispatches when cancel_turn fires. A cancel that
      # raced ahead of token registration is applied immediately under the
      # same lock cancel_turn reads the token.
      def register_turn_cancel_token
        token = Rubik::Orchestrator::TaskCancellation.new
        @state_mutex.synchronize do
          @active_cancel_token = token
          token.cancel!(SessionTurns::CANCEL_REASON) if @cancel_requested
        end
        provide_cancel_token(token)
        token
      end

      def build_loop_runner(provider, model, on_step, max_steps: 40, warn_at_ratio: 0.75,
                            context_limit: nil, max_output_tokens: nil)
        # @active_loop is intentionally activated from Loop#run's on_run_ready:
        # hook rather than here, because Loop#run resets subagent_notice_inbox
        # at run start and would drop notices enqueued before that reset.
        Rubik::Orchestrator::Loop.new(
          provider: provider,
          tool_registry: @tool_registry,
          model: model,
          max_steps: max_steps,
          warn_at_ratio: warn_at_ratio,
          context_limit: context_limit,
          max_output_tokens: max_output_tokens,
          on_step: on_step,
          shell: @shell
        )
      end

      def run_loop_with_cleanup(loop_runner, prompt, model:, plan_only:, history:, token:, autonomous:,
                                goal_mode: false)
        result = loop_runner.run(
          prompt,
          model: model,
          plan_only: plan_only,
          goal_mode: goal_mode,
          conversation_history: history,
          cancellation_token: token,
          on_run_ready: ->(ready_loop) { activate_active_loop!(ready_loop) }
        )
        # A cancel that landed while the loop was finishing its last call
        # must not record a completed turn: raising here still runs the
        # ensure cleanup and skips record_assistant_reply!.
        raise Rubik::Orchestrator::CancelledError, token.reason if token.cancelled?

        result
      ensure
        # Clear @active_loop and drain the loop inbox under the same lock so
        # concurrent notices either appear here or take the idle history path.
        # The TASK_CANCELLATION coeffect is revoked immediately after the
        # drain — before stranded delivery can wake an autonomous turn that
        # registers its own token — so no stale token leaks to the next reader.
        stranded = finish_active_loop_and_drain(loop_runner, token)
        revoke_cancel_token!(token)
        @subagent_notice_router.deliver_notices(stranded, arm_wake: !autonomous)
      end

      # Stop subagents owned by the cancelled turn token. A failure here
      # must not break the cancel endpoint, but it is never silent either.
      def cancel_owned_subagents(token)
        return if token.nil? || !@subagent_supervisor.respond_to?(:cancel_owned)

        @subagent_supervisor.cancel_owned(token, timeout: cancel_timeout)
      rescue StandardError => e
        if defined?(Rubik::Log) && Rubik::Log.respond_to?(:warn)
          Rubik::Log.warn(:web, "[SessionTurns] cancel_owned failed: #{e.class}: #{PayloadSanitizer.redact_error_message(e)}")
        end
      end

      # Mirror REPL::TurnCancellation#normalize_cancel_timeout: invalid
      # config falls back to 2.0s so owned work never gets a zero deadline.
      def cancel_timeout
        seconds = Float(Rubik::Config.get(@config, "subagents.cancel_timeout", 2.0))
        return 2.0 unless seconds.finite?

        seconds.clamp(0.05, 30.0)
      rescue ArgumentError, TypeError
        2.0
      end

      def provide_cancel_token(token)
        @runtime_manager.context.provide(Rubik::Coeffects::TASK_CANCELLATION, token)
      rescue Rubik::Runtime::ContextDisposedError
        # Session disposed concurrently: the token still reaches the loop
        # via the cancellation_token: keyword; only subagent inheritance
        # through the context is unavailable.
        nil
      end

      # Identity-guarded inverse of provide_cancel_token, mirroring
      # revoke_goal_ledger!: only unprovide when the context still holds
      # this turn's token, so a newer turn's coeffect is never clobbered.
      def revoke_cancel_token!(token)
        return unless token

        current = Rubik::Coeffects.get(@runtime_manager.context, Rubik::Coeffects::TASK_CANCELLATION)
        @runtime_manager.unprovide(Rubik::Coeffects::TASK_CANCELLATION) if current.equal?(token)
      rescue Rubik::Runtime::ContextDisposedError
        nil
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

      def record_user_prompt!(prompt)
        @recorder.record_user_turn(prompt.to_s)
        @state_mutex.synchronize { @conversation_history << deep_dup_row({ role: "user", content: prompt.to_s }) }
      end

      def record_step_event!(event)
        return unless event.is_a?(Hash) && @recorder

        type = (event[:type] || event["type"]).to_s
        tool = (event[:tool] || event["tool"]).to_s
        return if tool.empty?

        call_id = event[:call_id] || event["call_id"]
        case type
        when "tool_call"
          @recorder.record_tool_call(tool, event[:args] || event["args"] || {}, call_id: call_id)
        when "tool_result"
          @recorder.record_tool_result(
            tool,
            event[:output] || event["output"] || "",
            status: event[:status] || event["status"] || :ok,
            call_id: call_id
          )
        end
      end

      def record_assistant_reply!(result)
        # Include empty-text replies in the terminal cancellation check so a
        # cancel landing after the loop cannot be silently dropped.
        raise Rubik::Orchestrator::CancelledError, SessionTurns::CANCEL_REASON if cancel_requested?

        assistant_text = extract_assistant_text(result)
        return if assistant_text.empty?

        @state_mutex.synchronize do
          # Serialize with cancel_turn: a cancel that landed while the loop
          # was finishing must not be followed by an assistant reply.
          raise Rubik::Orchestrator::CancelledError, SessionTurns::CANCEL_REASON if @cancel_requested

          @recorder.record_assistant_response(assistant_text)
          @conversation_history << deep_dup_row({ role: "assistant", content: assistant_text })
        end
      end

      def extract_assistant_text(result)
        return result.to_s unless result.is_a?(Hash)

        (result[:output] || result[:content] || result[:final_answer] || result[:text] || "").to_s
      end
    end
  end
end
