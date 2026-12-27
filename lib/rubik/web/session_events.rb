# frozen_string_literal: true

module Rubik
  module Web
    # Event normalization and EventBus bridging helpers for Session.
    module SessionEvents
      SENSITIVE_KEY_PATTERN = /api_key|secret|token|password|authorization/i

      # The last four names mirror Rubik::SubagentContract::Notices::*_EVENT
      # (no Rubik::Events leaf constants exist for them yet).
      SUBAGENT_BUS_EVENTS = [
        Rubik::Events::SUBAGENT_COMPLETED,
        Rubik::Events::SUBAGENT_ERROR_PAUSED,
        Rubik::Events::SUBAGENT_MESSAGE_TO_PARENT,
        Rubik::Events::UNIT_STATE_CHANGED,
        :subagent_budget_exhausted,
        :subagent_context_compacted,
        :subagent_auto_apply_failed,
        :subagent_question
      ].freeze

      FORWARDED_BUS_EVENTS = ([Rubik::Events::TURN_FINISHED] + SUBAGENT_BUS_EVENTS).freeze

      private

      def subscribe_event_bus!
        FORWARDED_BUS_EVENTS.each do |event_name|
          @event_bus.subscribe(event_name, context: @context) do |payload|
            next if disposed?

            normalized = normalize_bus_event(event_name, payload)
            @subagent_tracker.record(event_name, normalized[:data]) if SUBAGENT_BUS_EVENTS.include?(event_name)
            @broadcaster.publish(normalized)
          end
        end
      end

      def normalize_step_event(event)
        if event.is_a?(Hash)
          event_type = (event[:type] || event["type"] || "step").to_s
          data = sanitize_payload(event.reject { |k, _| k.to_s == "type" })
          { event: event_type, data: data.merge(session_id: @id) }
        else
          { event: "step", data: { session_id: @id, value: event.to_s } }
        end
      end

      def normalize_bus_event(event_name, payload)
        data = payload.is_a?(Hash) ? sanitize_payload(payload) : { value: payload.to_s }
        { event: event_name.to_s, data: data.merge(session_id: @id) }
      end

      def sanitize_payload(obj)
        case obj
        when Hash
          obj.each_with_object({}) do |(key, value), acc|
            next if SENSITIVE_KEY_PATTERN.match?(key.to_s)

            acc[key] = sanitize_payload(value)
          end
        when Array
          obj.map { |item| sanitize_payload(item) }
        when String, Numeric, TrueClass, FalseClass, NilClass
          obj
        else
          obj.to_s
        end
      end

      def sanitize_error_message(error)
        message = error.message.to_s.lines.first.to_s.strip
        message.empty? ? error.class.name : message[0, 300]
      end
    end
  end
end
