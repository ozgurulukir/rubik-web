# frozen_string_literal: true

require "json"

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
      # JSON's default generator nesting limit is 100; bound well below it so
      # untrusted upstream payloads cannot raise JSON::NestingError.
      MAX_JSON_DEPTH = 50
      # Shared DAGs can expand exponentially under depth/cycle bounds alone;
      # a total node budget keeps traversal and serialized output bounded.
      MAX_JSON_NODES = 10_000
      DEPTH_MARKER = "[max depth]"
      CYCLE_MARKER = "[cyclic]"
      TRUNCATION_MARKER = "[truncated]"
      PATH_MARKER = "[path]"
      PATH_ERROR_MESSAGE = "Invalid path"
      # Absolute Unix/home/drive paths and file:// URIs in upstream error text
      # can disclose workspace roots, allowed external dirs, or the user's home
      # directory. Relative paths and other URL path segments are left intact.
      ABSOLUTE_PATH_PATTERN = %r{
        (?<![\w/\\])
        (?:
          file:(?:/{1,3}[\w.@+~%-]+(?:/[\w.@+~%-]+)*)
          |
          (?:~|[A-Za-z]:)?/[\w.@+~%-]+(?:/[\w.@+~%-]+)*/?
          |
          [A-Za-z]:\\[\w.@+~%-]+(?:\\[\w.@+~%-]+)*\\?
        )
      }x
      PATH_ERROR_PREFIXES = [
        "Path traversal attempt blocked:",
        "Path must stay within workspace root:",
        PATH_ERROR_MESSAGE
      ].freeze

      module_function

      def sanitize(obj)
        sanitize_bounded(obj, 0, {}.compare_by_identity, { remaining: MAX_JSON_NODES })
      end

      def sanitize_bounded(obj, depth, ancestors, budget)
        return TRUNCATION_MARKER if budget[:remaining] <= 0
        return DEPTH_MARKER if depth >= MAX_JSON_DEPTH
        return CYCLE_MARKER if (obj.is_a?(Hash) || obj.is_a?(Array)) && ancestors[obj]

        budget[:remaining] -= 1
        case obj
        when Hash
          ancestors[obj] = true
          begin
            result = {}
            obj.each do |key, value|
              break if budget[:remaining] <= 0
              next if sensitive_key?(key)

              result[safe_key(key)] = sanitize_bounded(value, depth + 1, ancestors, budget)
            end
            result[TRUNCATION_MARKER] = TRUNCATION_MARKER if budget[:remaining] <= 0 && result.size < obj.size
            result
          ensure
            ancestors.delete(obj)
          end
        when Array
          ancestors[obj] = true
          begin
            result = []
            obj.each do |item|
              break if budget[:remaining] <= 0

              result << sanitize_bounded(item, depth + 1, ancestors, budget)
            end
            result << TRUNCATION_MARKER if budget[:remaining] <= 0 && result.size < obj.size
            result
          ensure
            ancestors.delete(obj)
          end
        when String
          redact_text(scrub_text(obj))
        when Numeric, TrueClass, FalseClass, NilClass
          obj
        else
          redact_text(scrub_text(obj.to_s))
        end
      end

      def sensitive_key?(key)
        SENSITIVE_KEY_PATTERN.match?(normalize_key(key))
      end

      def redact_text(text)
        defined?(Rubik::Redactor) && Rubik::Redactor.respond_to?(:redact) ? Rubik::Redactor.redact(text) : text
      end

      # Scrubs absolute filesystem paths and file:// URIs from arbitrary text,
      # preserving relative paths and ordinary URL path segments.
      def redact_paths(text)
        text.to_s.gsub(ABSOLUTE_PATH_PATTERN, PATH_MARKER)
      end

      # Single redaction point for exception text leaving the process via
      # SSE payloads, JSON errors, or logs: first line only (no multi-line
      # dumps or backtraces), secret-shaped substrings masked, absolute
      # paths scrubbed, bounded.
      def redact_error_message(error, limit: 300)
        safe_limit = limit.nil? || !limit.respond_to?(:to_i) ? 300 : limit.to_i.clamp(0, 300)
        raw = (error.respond_to?(:message) ? error.message.to_s : error.to_s).dup.force_encoding(Encoding::UTF_8).scrub
        first_line = raw.lines.first.to_s.delete("\0").strip
        first_line = error.class.name.to_s if first_line.empty? && !error.is_a?(String)

        redact_paths(redact_text(first_line))[0, safe_limit].to_s
      end

      # User-facing error text: replaces upstream path/validation failures
      # with a generic message and applies redact_error_message to everything
      # else so no absolute filesystem path or secret reaches the browser.
      def error_message_for(error, limit: 300)
        return PATH_ERROR_MESSAGE if path_error?(error)

        redact_error_message(error, limit: limit)
      end

      def path_error?(error)
        return true if defined?(Rubik::Buffer::InvalidPathError) && error.is_a?(Rubik::Buffer::InvalidPathError)

        text = redact_error_message(error, limit: 300)
        PATH_ERROR_PREFIXES.any? { |prefix| text.start_with?(prefix) }
      end

      def normalize_key(key)
        safe = scrub_text(key)
        defined?(Rubik::Redactor) && Rubik::Redactor.respond_to?(:normalize_key) ? Rubik::Redactor.normalize_key(safe) : safe
      rescue ArgumentError
        safe
      end

      # Removes NUL bytes and invalid UTF-8 sequences before untrusted text is
      # embedded in HTML or passed to filesystem helpers such as File.basename.
      def scrub_text(text)
        text.to_s.dup.force_encoding(Encoding::UTF_8).scrub.delete("\0")
      end

      # Keeps hash keys JSON-serializable without changing the type of valid keys.
      def safe_key(key)
        case key
        when String
          key.valid_encoding? && !key.include?("\0") ? key : scrub_text(key)
        when Symbol
          text = key.to_s
          text.valid_encoding? && !text.include?("\0") ? key : scrub_text(text).to_sym
        else
          key
        end
      end

      # Single depth-bounded, redaction-preserving JSON serializer for partial
      # presenters. Non-finite floats become JSON null, cycles and over-deep
      # nodes become short markers, and any unexpected generator failure
      # degrades to a JSON empty value of the same shape instead of raising
      # into an HTTP request.
      def json_safe(value, pretty: false)
        safe = json_safe_value(value)
        pretty ? JSON.pretty_generate(safe) : JSON.generate(safe)
      rescue JSON::JSONError, TypeError, ArgumentError
        fallback = case value
                   when Array then []
                   when Hash then {}
                   end
        pretty ? JSON.pretty_generate(fallback) : JSON.generate(fallback)
      end

      def json_safe_value(value, depth: 0, ancestors: {}.compare_by_identity, budget: { remaining: MAX_JSON_NODES })
        return TRUNCATION_MARKER if budget[:remaining] <= 0
        return DEPTH_MARKER if depth >= MAX_JSON_DEPTH
        return CYCLE_MARKER if (value.is_a?(Hash) || value.is_a?(Array)) && ancestors[value]

        budget[:remaining] -= 1
        case value
        when Hash
          ancestors[value] = true
          begin
            result = {}
            value.each do |key, item|
              break if budget[:remaining] <= 0
              next if sensitive_key?(key)

              result[safe_key(key)] = json_safe_value(item, depth: depth + 1, ancestors: ancestors, budget: budget)
            end
            result[TRUNCATION_MARKER] = TRUNCATION_MARKER if budget[:remaining] <= 0 && result.size < value.size
            result
          ensure
            ancestors.delete(value)
          end
        when Array
          ancestors[value] = true
          begin
            result = []
            value.each do |item|
              break if budget[:remaining] <= 0

              result << json_safe_value(item, depth: depth + 1, ancestors: ancestors, budget: budget)
            end
            result << TRUNCATION_MARKER if budget[:remaining] <= 0 && result.size < value.size
            result
          ensure
            ancestors.delete(value)
          end
        when Float
          value.finite? ? value : nil
        when Numeric, TrueClass, FalseClass, NilClass
          value
        else
          sanitize(value)
        end
      end
    end
  end
end
