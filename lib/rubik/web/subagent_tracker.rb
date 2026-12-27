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
        "unit_state_changed" => "updated",
        "subagent_budget_exhausted" => "budget_exhausted",
        "subagent_context_compacted" => "context_compacted",
        "subagent_auto_apply_failed" => "auto_apply_failed",
        "subagent_question" => "question"
      }.freeze

      LIVE_LIMIT = 50
      PROMPT_LIMIT = 2000
      RESULT_LIMIT = 4000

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
          summary: extract_summary(event_str, sanitized),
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

      # Sanitized deep copy of an arbitrary payload (sensitive keys stripped).
      # Public so routes can serialize live supervisor instances the same way.
      def sanitize(obj)
        sanitize_value(obj)
      end

      # Serialized live instances from a subagent supervisor (active, finished,
      # and dependency-queued specs), bounded and sanitized. Never raises:
      # a broken supervisor yields an empty list rather than a failed request.
      def live_snapshot(supervisor)
        return [] if supervisor.nil? || !supervisor.respond_to?(:list)

        Array(supervisor.list).first(LIVE_LIMIT).filter_map do |inst|
          serialize_live(inst)
        rescue StandardError
          nil
        end
      rescue StandardError
        []
      end

      private

      def serialize_live(inst)
        data = inst.respond_to?(:to_h) ? inst.to_h : {}
        data = fallback_live_data(inst) if data.nil? || data.empty?
        data = data.merge(prompt: inst.prompt) if inst.respond_to?(:prompt) && !data.key?(:prompt) && !data.key?("prompt")
        data[:prompt] = truncate(data[:prompt], PROMPT_LIMIT) if data.key?(:prompt)
        data[:result] = truncate(data[:result], RESULT_LIMIT) if data.key?(:result)
        data[:id] = data[:id].to_s if data.key?(:id) && !data[:id].nil?
        sanitize_value(data)
      end

      # Shape for supervisor entries without a usable #to_h (e.g.
      # dependency-queued DeferredSpecs): read the public readers directly.
      def fallback_live_data(inst)
        {
          id: reader_or_nil(inst, :id),
          parent_id: reader_or_nil(inst, :parent_id),
          role: reader_or_nil(inst, :role),
          type: reader_or_nil(inst, :type_name),
          state: reader_or_nil(inst, :state)&.to_s,
          prompt: reader_or_nil(inst, :prompt),
          max_steps: reader_or_nil(inst, :max_steps)
        }
      end

      def reader_or_nil(obj, name)
        obj.respond_to?(name) ? obj.public_send(name) : nil
      end

      def truncate(value, limit)
        return value if value.nil?

        text = value.to_s
        text.length > limit ? text[0, limit] : value
      end

      def extract_id(data)
        raw = fetch_first(data, ["subagent_id", "unit_id", "agent_id", "id", "sender_id", "name"])
        raw&.to_s
      end

      def extract_status(event_str, data)
        raw = fetch_first(data, ["to_state", "state", "status"])
        return raw.to_s unless raw.nil? || raw.to_s.strip.empty?

        DEFAULT_STATUS_BY_EVENT.fetch(event_str, "info")
      end

      def extract_summary(event_str, data)
        if event_str == "unit_state_changed"
          transition = [fetch_first(data, ["from_state"]), fetch_first(data, ["to_state"])]
          transition = transition.compact.map(&:to_s).reject(&:empty?)
          unless transition.empty?
            text = transition.join(" → ")
            reason = fetch_first(data, ["reason"]).to_s.lines.first.to_s.strip
            text = "#{text} — #{reason}" unless reason.empty?
            return text[0, MAX_SUMMARY_LENGTH]
          end
        end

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
