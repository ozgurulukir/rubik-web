# frozen_string_literal: true

module Rubik
  module Web
    # Shared recursive payload sanitizer that strips sensitive keys
    # (API keys, secrets, tokens, passwords, credentials, cookies,
    # authorization headers) and redacts secret-shaped text before data
    # is stored in trackers or published over SSE.
    module PayloadSanitizer
      SENSITIVE_KEY_PATTERN = /api[_-]?key|private[_-]?key|access[_-]?key|session[_-]?key|token|secret|password|passwd|passphrase|authorization|credential|cookie|auth(?=\b|_)/i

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

      def normalize_key(key)
        defined?(Rubik::Redactor) && Rubik::Redactor.respond_to?(:normalize_key) ? Rubik::Redactor.normalize_key(key) : key.to_s
      end
    end
  end
end
