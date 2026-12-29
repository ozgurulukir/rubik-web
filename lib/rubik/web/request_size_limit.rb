# frozen_string_literal: true

require "json"
require "stringio"
require_relative "content_security_policy"

module Rubik
  module Web
    # Rack middleware that caps request-body size (#48). Prompt, goal,
    # approval-answer, and history-resume endpoints previously accepted
    # arbitrarily large bodies, enabling memory/CPU abuse before any
    # routing, CSRF, or parameter validation ran.
    #
    # Enforcement happens before the wrapped app sees the request:
    # a declared Content-Length over the cap is rejected immediately,
    # and the body is otherwise read with a bounded read of
    # +max_bytes + 1+ so chunked/streamed bodies without (or with a
    # lying) Content-Length are measured by actual bytes. Bodies of
    # exactly +max_bytes+ are allowed; anything larger returns 413
    # with a static JSON error (no request data echoed). Only methods
    # that carry an entity body are capped, so GET/SSE streams and
    # other body-less requests pass through untouched.
    class RequestSizeLimit
      DEFAULT_LIMIT = 1_048_576
      BODY_METHODS = ["POST", "PUT", "PATCH", "DELETE"].freeze

      attr_reader :max_bytes

      def self.validate_max_bytes!(value)
        return value if value.is_a?(Integer) && value.positive?

        raise ArgumentError,
              "Cannot start because max_request_bytes must be a positive Integer (got #{value.inspect}). " \
              "To fix, pass a positive max_request_bytes such as #{DEFAULT_LIMIT}."
      end

      def initialize(app, max_bytes: DEFAULT_LIMIT)
        @app = app
        @max_bytes = self.class.validate_max_bytes!(max_bytes)
      end

      def call(env)
        return @app.call(env) unless BODY_METHODS.include?(env["REQUEST_METHOD"].to_s.upcase)

        declared = declared_length(env)
        return payload_too_large if declared && declared > @max_bytes

        input = env["rack.input"]
        return @app.call(env) if input.nil?

        body = read_bounded(input)
        return payload_too_large if body.bytesize > @max_bytes

        env["rack.input"] = StringIO.new(body)
        env["CONTENT_LENGTH"] = body.bytesize.to_s
        @app.call(env)
      rescue IOError, Errno::ECONNRESET, Errno::EPIPE
        bad_request
      end

      private

      # Loop because some Rack inputs return short reads; stop after
      # @max_bytes + 1 bytes so oversize detection never buffers more
      # than one byte past the cap.
      def read_bounded(input)
        body = +""
        while body.bytesize <= @max_bytes
          chunk = input.read(@max_bytes + 1 - body.bytesize)
          break if chunk.nil? || chunk.empty?

          body << chunk
        end
        body
      end

      def bad_request
        body = JSON.generate(error: "Request body could not be read")
        [400, error_headers(body), [body]]
      end

      # Untrusted: non-numeric/negative values are ignored here because
      # the bounded read below measures the actual body regardless.
      def declared_length(env)
        raw = env["CONTENT_LENGTH"].to_s.strip
        return nil unless raw.match?(/\A\d+\z/)

        Integer(raw, 10)
      end

      def payload_too_large
        body = JSON.generate(
          error: "Request body too large: exceeds the maximum allowed size of #{@max_bytes} bytes"
        )
        [413, error_headers(body), [body]]
      end

      def error_headers(body)
        {
          "content-type" => "application/json",
          "content-length" => body.bytesize.to_s,
          "x-content-type-options" => "nosniff",
          "x-frame-options" => "DENY",
          "referrer-policy" => "no-referrer",
          "content-security-policy" => ContentSecurityPolicy::VALUE
        }
      end
    end
  end
end
