# frozen_string_literal: true

module Rubik
  module Web
    # Turn execution, cancellation, and conversation history helpers for Session.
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
        @approval_broker.cancel_all!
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

      # Stop subagents owned by the cancelled turn token. A failure here
      # must not break the cancel endpoint, but it is never silent either.
      def cancel_owned_subagents(token)
        return if token.nil? || !@subagent_supervisor.respond_to?(:cancel_owned)

        @subagent_supervisor.cancel_owned(token, timeout: cancel_timeout)
      rescue StandardError => e
        Rubik::Log.warn(:web, "[SessionTurns] cancel_owned failed: #{e.class}: #{e.message}") if defined?(Rubik::Log) && Rubik::Log.respond_to?(:warn)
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

      def register_worker_thread(thread)
        @state_mutex.synchronize { @worker_thread = thread if @turn_active }
      end

      def clear_turn_state!
        @state_mutex.synchronize do
          @worker_thread = nil
          @turn_active = false
          @cancel_requested = false
          @active_cancel_token = nil
        end
      end

      def execute_turn(prompt, on_step:, model:, plan_only:, autonomous: false)
        @turn_mutex.synchronize do
          active_provider, active_model = resolve_provider_and_model(prompt, model)
          history_snapshot = conversation_history

          # Per-turn cooperative cancellation token: published into the
          # session context so subagents spawned by this turn inherit it
          # (the turn owns them), and handed to Loop#run so the loop stops
          # between steps/chunks/tool dispatches when cancel_turn fires.
          # A cancel that raced ahead of token registration is applied
          # immediately under the same lock cancel_turn reads the token.
          token = Rubik::Orchestrator::TaskCancellation.new
          @state_mutex.synchronize do
            @active_cancel_token = token
            token.cancel!(CANCEL_REASON) if @cancel_requested
          end
          provide_cancel_token(token)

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
              conversation_history: history_snapshot,
              cancellation_token: token
            )
            # A cancel that landed while the loop was finishing its last
            # call must not record a completed turn: raising here still
            # runs the ensure cleanup and skips record_turn_history!.
            raise Rubik::Orchestrator::CancelledError, token.reason if token.cancelled?
          ensure
            # Notices enqueued after the final step never drain inside the
            # loop; deliver them into history before releasing the loop.
            @subagent_notice_router.deliver_stranded(loop_runner, arm_wake: !autonomous)
            @state_mutex.synchronize do
              @active_loop = nil if @active_loop.equal?(loop_runner)
              @active_cancel_token = nil if @active_cancel_token.equal?(token)
            end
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
          @active_cancel_token = nil
        end
      end

      def provide_cancel_token(token)
        @runtime_manager.context.provide(Rubik::Coeffects::TASK_CANCELLATION, token)
      rescue Rubik::Runtime::ContextDisposedError
        # Session disposed concurrently: the token still reaches the loop
        # via the cancellation_token: keyword; only subagent inheritance
        # through the context is unavailable.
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
