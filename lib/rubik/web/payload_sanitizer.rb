# frozen_string_literal: true

module Rubik
  module Web
    # Shared recursive payload sanitizer that strips sensitive keys
    # (API keys, secrets, tokens, passwords, credentials, cookies,
    # authorization headers, session identifiers) and redacts secret-shaped
    # text before data is stored in trackers or published over SSE.
    module PayloadSanitizer
      SENSITIVE_KEY_PATTERN = Regexp.new(
        [
          "api[_-]?key", "private[_-]?key", "access[_-]?key", "session[_-]?key", "session[_-]?id",
          "token", "secret", "password", "passwd", "passphrase", "authorization",
          "bearer", "credential", "cookie", "auth(?=\\b|_)"
        ].join("|"), Regexp::IGNORECASE
      )

      module_function

      def sanitize(obj)
        case obj
        when Hash
          obj.each_with_object({}) do |(key, value), acc|
            next if sensitive_key?(key)

            acc[key] = sanitize(value)
          end
        when Array
          obj.map { |item| sanitize(item) }
        when String
          redact_text(obj)
        when Numeric, TrueClass, FalseClass, NilClass
          obj
        else
          redact_text(obj.to_s)
        end
      end

      def sensitive_key?(key)
        SENSITIVE_KEY_PATTERN.match?(normalize_key(key))
      end

      def redact_text(text)
        defined?(Rubik::Redactor) && Rubik::Redactor.respond_to?(:redact) ? Rubik::Redactor.redact(text) : text
      end

      # Single redaction point for exception text leaving the process via
      # SSE payloads, JSON errors, or logs: first line only (no multi-line
      # dumps or backtraces), secret-shaped substrings masked, bounded.
      def redact_error_message(error, limit: 300)
        safe_limit = limit.nil? || !limit.respond_to?(:to_i) ? 300 : limit.to_i.clamp(0, 300)
        raw = (error.respond_to?(:message) ? error.message.to_s : error.to_s).dup.force_encoding(Encoding::UTF_8).scrub
        first_line = raw.lines.first.to_s.strip
        first_line = error.class.name.to_s if first_line.empty? && !error.is_a?(String)

        redact_text(first_line).to_s[0, safe_limit].to_s
      end

      def normalize_key(key)
        defined?(Rubik::Redactor) && Rubik::Redactor.respond_to?(:normalize_key) ? Rubik::Redactor.normalize_key(key) : key.to_s
      end
    end
  end
end
