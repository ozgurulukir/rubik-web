# frozen_string_literal: true

require "time"

module Rubik
  module Web
    # Thread-safe, bounded ring buffer tracking sanitized subagent and unit
    # lifecycle events for a single web session.
    class SubagentTracker
      DEFAULT_MAX_EVENTS = 100
      MAX_SUMMARY_LENGTH = 300
      SENSITIVE_KEY_PATTERN = /api_key|secret|token|password|authorization/i

      DEFAULT_STATUS_BY_EVENT = {
        "subagent_completed" => "completed",
        "subagent_error_paused" => "error_paused",
        "subagent_message_to_parent" => "message",
        "unit_state_changed" => "updated"
      }.freeze

      def initialize(max_events: DEFAULT_MAX_EVENTS)
        @max_events = [max_events.to_i, 1].max
        @mutex = Mutex.new
        @events = []
      end

      def record(event_name, payload)
        sanitized = sanitize_value(payload.is_a?(Hash) ? payload : { value: payload.to_s })
        event_str = event_name.to_s
        entry = {
          id: extract_id(sanitized),
          event: event_str,
          status: extract_status(event_str, sanitized),
          summary: extract_summary(sanitized),
          payload: sanitized,
          timestamp: Time.now.utc.iso8601
        }

        @mutex.synchronize do
          @events << entry
          @events.shift while @events.size > @max_events
        end

        entry
      end

      def snapshot
        @mutex.synchronize do
          @events.map { |entry| deep_copy(entry) }
        end
      end

      def clear!
        @mutex.synchronize { @events.clear }
      end

      private

      def extract_id(data)
        raw = fetch_first(data, ["subagent_id", "unit_id", "agent_id", "id", "name"])
        raw&.to_s
      end

      def extract_status(event_str, data)
        raw = fetch_first(data, ["state", "status"])
        return raw.to_s unless raw.nil? || raw.to_s.strip.empty?

        DEFAULT_STATUS_BY_EVENT.fetch(event_str, "info")
      end

      def extract_summary(data)
        raw = fetch_first(data, ["message", "summary", "error", "reason", "output", "text", "state", "status"])
        return "" if raw.nil?

        text = raw.to_s.lines.first.to_s.strip
        text[0, MAX_SUMMARY_LENGTH]
      end

      def fetch_first(hash, keys)
        keys.each do |key|
          return hash[key] if hash.key?(key) && !hash[key].nil?

          sym = key.to_sym
          return hash[sym] if hash.key?(sym) && !hash[sym].nil?
        end
        nil
      end

      def sanitize_value(obj)
        case obj
        when Hash
          obj.each_with_object({}) do |(key, value), acc|
            next if SENSITIVE_KEY_PATTERN.match?(key.to_s)

            acc[key] = sanitize_value(value)
          end
        when Array
          obj.map { |item| sanitize_value(item) }
        when String, Numeric, TrueClass, FalseClass, NilClass
          obj
        else
          obj.to_s
        end
      end

      def deep_copy(obj)
        case obj
        when Hash
          obj.transform_values { |value| deep_copy(value) }
        when Array
          obj.map { |item| deep_copy(item) }
        when String
          obj.dup
        else
          obj
        end
      end
    end
  end
end
