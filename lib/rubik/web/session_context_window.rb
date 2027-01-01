# frozen_string_literal: true

module Rubik
  module Web
    # Turn-boundary context window policy and root-turn chronicling.
    # Only the in-memory conversation window is compacted; the durable JSONL
    # transcript recorded by Session::Recorder is never modified.
    module SessionContextWindow
      private

      # Apply any staged pruner plan, then deterministically trim the window
      # to the model's effective input ceiling and entry cap.
      def compact_history_window!(apply_plan: true)
        harness = apply_plan ? pruner_harness : nil
        ceiling = history_ceiling

        @state_mutex.synchronize do
          window = @conversation_history
          if harness
            begin
              result = harness.take_applicable_plan!(window)
              window = result[0] if result.is_a?(Array) && result[0].is_a?(Array)
            rescue StandardError => e
              log_web_warn("staged prune apply failed for session #{@id}", e)
              window = @conversation_history
            end
          end

          trimmed = Rubik::Prompt::ContextCompactor.trim_history_to_budget(
            window,
            ceiling: ceiling,
            max_entries: Rubik::Prompt::ContextCompactor::DEFAULT_MAX_CONVERSATION_ENTRIES
          )
          @conversation_history = trimmed unless trimmed.equal?(window) && trimmed.size == window.size
          @conversation_history.size
        end
      rescue StandardError => e
        log_web_warn("history compaction failed for session #{@id}", e)
        conversation_history.size
      end

      def history_ceiling
        return nil unless @shell&.llm_registry

        spec = @shell.current_model_spec
        return nil unless spec.is_a?(Hash)

        @shell.llm_registry.effective_input_limit_for(spec["provider"], spec["name"])
      rescue StandardError => e
        log_web_warn("input ceiling lookup failed for session #{@id}", e)
        nil
      end

      # Single TURN_FINISHED emission point for root web turns, matching
      # Rubik::REPL::TurnRecorder#emit_turn_finished's payload shape. Emitted
      # after the assistant reply is recorded so cancelled turns are excluded.
      def emit_turn_finished!(prompt:, result:)
        return unless @event_bus.respond_to?(:post)

        loop_instance = result.is_a?(Hash) ? result[:loop_instance] : nil
        activity = loop_instance.respond_to?(:activity) ? loop_instance.activity : nil
        tools = activity.respond_to?(:tool_tally) ? activity.tool_tally : ""
        raw_tokens = result.is_a?(Hash) ? result[:tokens] : nil
        tokens = if raw_tokens.is_a?(Hash)
                   raw_tokens.values.filter_map { |v| v.to_i if v.respond_to?(:to_i) }.sum
                 else
                   raw_tokens.to_i
                 end

        @event_bus.post(
          Rubik::Events::TURN_FINISHED,
          {
            kind: "success",
            prompt: PayloadSanitizer.redact_text(prompt.to_s),
            outcome: PayloadSanitizer.redact_text(extract_assistant_text(result)),
            tools: PayloadSanitizer.redact_text(tools.to_s),
            tokens: tokens
          },
          subsystem: :web
        )
      rescue StandardError => e
        log_web_warn("turn-finished emission failed for session #{@id}", e)
        nil
      end

      def log_web_warn(action, error)
        return unless defined?(Rubik::Log) && Rubik::Log.respond_to?(:warn)

        first_line = PayloadSanitizer.redact_error_message(error)
        Rubik::Log.warn(:web, "[Session] #{action}: #{error.class}: #{first_line}")
      rescue StandardError
        nil
      end
    end
  end
end
