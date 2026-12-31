# frozen_string_literal: true

module Rubik
  module Web
    # Event normalization and EventBus bridging helpers for Session.
    module SessionEvents
      SENSITIVE_KEY_PATTERN = PayloadSanitizer::SENSITIVE_KEY_PATTERN

      # The last four names mirror Rubik::SubagentContract::Notices::*_EVENT
      # (no Rubik::Events leaf constants exist for them yet).
      SUBAGENT_BUS_EVENTS = [
        Rubik::Events::SUBAGENT_STARTED,
        Rubik::Events::SUBAGENT_STATE_CHANGED,
        Rubik::Events::SUBAGENT_COMPLETED,
        Rubik::Events::SUBAGENT_ERROR_PAUSED,
        Rubik::Events::SUBAGENT_MESSAGE_TO_PARENT,
        Rubik::Events::UNIT_STATE_CHANGED,
        :subagent_budget_exhausted,
        :subagent_context_compacted,
        :subagent_auto_apply_failed,
        :subagent_question
      ].freeze

      # Both carry applied_files: completion-time auto-apply (0.27) and
      # mid-run AutoApply.report_applied flushes (0.28, informational/non-waking).
      AUTO_APPLY_APPLIED_EVENTS = [
        Rubik::Events::SUBAGENT_COMPLETED,
        Rubik::Events::SUBAGENT_AUTO_APPLIED
      ].freeze

      FORWARDED_BUS_EVENTS = (
        [Rubik::Events::TURN_FINISHED, Rubik::Events::GOAL_FINISHED, Rubik::Events::GOAL_SUSPENDED] +
        SUBAGENT_BUS_EVENTS
      ).freeze

      # SUBAGENT_AUTO_APPLIED is informational/non-waking with no client-side
      # handler; subscribe only to synthesize buffer_updated, never forward raw.
      AUTO_APPLY_ONLY_EVENTS = (AUTO_APPLY_APPLIED_EVENTS - FORWARDED_BUS_EVENTS).freeze

      private

      def subscribe_event_bus!
        (FORWARDED_BUS_EVENTS + AUTO_APPLY_ONLY_EVENTS).each do |event_name|
          forwards = FORWARDED_BUS_EVENTS.include?(event_name)
          tracks = SUBAGENT_BUS_EVENTS.include?(event_name)
          auto_applies = AUTO_APPLY_APPLIED_EVENTS.include?(event_name)
          @event_bus.subscribe(event_name, context: @context) do |payload|
            next if disposed?

            normalized = normalize_bus_event(event_name, payload)
            @subagent_tracker.record(event_name, normalized[:data], sanitized: true) if tracks
            @broadcaster.publish(normalized) if forwards
            publish_subagent_auto_apply_buffer_updated(normalized[:data]) if auto_applies
          end
        end
      end

      def publish_subagent_auto_apply_buffer_updated(data)
        return unless data.is_a?(Hash)

        raw = data[:applied_files]
        raw = data["applied_files"] if raw.nil?
        return unless raw.is_a?(Array)

        applied = raw.filter_map do |entry|
          next if entry.nil?

          path = entry.to_s.strip
          path unless path.empty?
        end
        return if applied.empty?

        @broadcaster.publish(
          event: "buffer_updated",
          data: PayloadSanitizer.sanitize(
            session_id: @id,
            action: "auto_apply",
            reason: "subagent_auto_apply",
            applied: applied
          )
        )
      end

      def normalize_step_event(event)
        if event.is_a?(Hash)
          event_type = (event[:type] || event["type"] || "step").to_s
          data = sanitize_payload(event.reject { |k, _| k.to_s == "type" })
          { event: event_type, data: data.merge(session_id: @id) }
        else
          { event: "step", data: { session_id: @id, value: PayloadSanitizer.sanitize(event) } }
        end
      end

      def normalize_bus_event(event_name, payload)
        data = payload.is_a?(Hash) ? sanitize_payload(payload) : { value: PayloadSanitizer.sanitize(payload) }
        { event: event_name.to_s, data: data.merge(session_id: @id) }
      end

      def sanitize_payload(obj)
        PayloadSanitizer.sanitize(obj)
      end

      def sanitize_error_message(error)
        PayloadSanitizer.redact_error_message(error)
      end
    end
  end
end
