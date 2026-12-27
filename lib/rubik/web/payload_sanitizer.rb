# frozen_string_literal: true

module Rubik
  module Web
    # Shared recursive payload sanitizer that strips sensitive keys
    # (API keys, secrets, tokens, passwords, authorization headers)
    # before data is stored in trackers or published over SSE.
    module PayloadSanitizer
      SENSITIVE_KEY_PATTERN = /api_key|secret|token|password|authorization/i

      module_function

      def sanitize(obj)
        case obj
        when Hash
          obj.each_with_object({}) do |(key, value), acc|
            next if SENSITIVE_KEY_PATTERN.match?(key.to_s)

            acc[key] = sanitize(value)
          end
        when Array
          obj.map { |item| sanitize(item) }
        when String, Numeric, TrueClass, FalseClass, NilClass
          obj
        else
          obj.to_s
        end
      end
    end
  end
end
