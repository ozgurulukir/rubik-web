# frozen_string_literal: true

require "json"
require "rubik"
require_relative "payload_sanitizer"

module Rubik
  module Web
    # Parses persisted JSONL session transcripts into normalized message
    # hashes while stripping sensitive keys and redacting secrets.
    module TranscriptReader
      USER_EVENT_TYPES = ["user_turn", "prompt", "input"].freeze
      ASSISTANT_EVENT_TYPES = ["assistant_response", "assistant"].freeze

      module_function

      def read(file)
        messages = []
        File.foreach(file, encoding: "UTF-8", invalid: :replace, undef: :replace) do |line|
          next if line.strip.empty?

          event = parse_json_line(line)
          next unless event.is_a?(Hash)

          entry = normalize_event(event)
          messages << entry if entry
        end
        messages
      end

      def redact_text(text)
        PayloadSanitizer.redact_text(text.to_s)
      end

      def parse_json_line(line)
        JSON.parse(line)
      rescue JSON::ParserError
        nil
      end

      def normalize_event(event)
        type = event["type"].to_s
        payload = sanitize_value(event["payload"])
        ts = event["ts"]&.to_s

        if USER_EVENT_TYPES.include?(type)
          content = extract_text(payload)
          return nil if content.empty?

          { role: "user", content: content, ts: ts }.compact
        elsif ASSISTANT_EVENT_TYPES.include?(type)
          content = extract_text(payload)
          return nil if content.empty?

          { role: "assistant", content: content, ts: ts }.compact
        elsif type == "tool_call" && payload.is_a?(Hash)
          {
            role: "tool_call",
            tool: payload["tool"].to_s,
            call_id: payload["call_id"],
            args: payload["args"],
            ts: ts
          }.compact
        elsif type == "tool_result" && payload.is_a?(Hash)
          {
            role: "tool_result",
            tool: payload["tool"].to_s,
            call_id: payload["call_id"],
            status: payload["status"].to_s,
            output: payload["output"],
            ts: ts
          }.compact
        end
      end

      def extract_text(payload)
        raw = case payload
              when Hash then payload["content"] || payload["text"] || payload["command"] || ""
              when String then payload
              else ""
              end
        redact_text(raw.to_s)
      end

      def sanitize_value(value)
        PayloadSanitizer.sanitize(value)
      end
    end
  end
end
