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

      # Untrusted transcripts are bounded before parsing so a huge or hostile
      # JSONL file cannot exhaust memory during read/resume/preview.
      MAX_FILE_BYTES = 8 * 1024 * 1024
      MAX_LINES = 5_000
      MAX_LINE_BYTES = 256 * 1024
      MAX_STRING_CHARS = 8_192
      MAX_PREVIEW_CHARS = 1_000
      TRUNCATION_MARKER = "[truncated]"

      class LimitExceededError < Rubik::Web::Error; end

      module_function

      def read(source)
        with_io(source) do |io|
          size = io.respond_to?(:size) ? io.size : nil
          raise LimitExceededError, "Transcript exceeds maximum size" if size && size > MAX_FILE_BYTES

          messages = []
          bytes = 0
          lines = 0
          while (line = io.gets(MAX_LINE_BYTES + 1))
            bytes += line.bytesize
            lines += 1
            raise LimitExceededError, "Transcript exceeds maximum size" if bytes > MAX_FILE_BYTES
            raise LimitExceededError, "Transcript exceeds maximum line count" if lines > MAX_LINES
            raise LimitExceededError, "Transcript line exceeds maximum size" if line.bytesize > MAX_LINE_BYTES

            next if line.strip.empty?

            event = parse_json_line(line)
            next unless event.is_a?(Hash)

            entry = truncate_value(normalize_event(event))
            messages << entry if entry
          end
          messages
        end
      end

      def with_io(source, &block)
        return block.call(source) if source.respond_to?(:gets)

        File.open(source.to_s, "rb", &block)
      end

      def redact_text(text, limit: nil)
        redacted = PayloadSanitizer.redact_text(PayloadSanitizer.scrub_text(text.to_s))
        return redacted if limit.nil? || redacted.length <= limit

        "#{redacted[0, limit]}#{TRUNCATION_MARKER}"
      end

      def parse_json_line(line)
        JSON.parse(line.dup.force_encoding(Encoding::UTF_8).scrub)
      rescue JSON::ParserError, EncodingError, ArgumentError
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
        redact_text(raw.to_s, limit: MAX_STRING_CHARS)
      end

      def sanitize_value(value)
        PayloadSanitizer.sanitize(value)
      end

      def truncate_value(value)
        case value
        when String
          value.length <= MAX_STRING_CHARS ? value : "#{value[0, MAX_STRING_CHARS]}#{TRUNCATION_MARKER}"
        when Hash
          value.transform_values { |item| truncate_value(item) }
        when Array
          value.map { |item| truncate_value(item) }
        else
          value
        end
      end
    end
  end
end
