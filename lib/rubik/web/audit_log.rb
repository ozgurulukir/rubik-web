# frozen_string_literal: true

require "rack/protection/host_authorization"
require "time"
require_relative "payload_sanitizer"

module Rubik
  module Web
    # Centralized security audit logging (#65). Emits structured,
    # single-line entries through the guarded/duck-typed upstream
    # Rubik::Log surface when present; absence (or a raising logger)
    # degrades silently so logging can never break request handling.
    #
    # Only event type, allow/deny result, client IP, method, path
    # (never the query string), and small sanitized detail fields are
    # logged. Tokens, cookies, Authorization/CSRF values, request
    # bodies, and headers wholesale are never passed in by callers,
    # and every field is additionally bounded/single-line sanitized
    # and redacted as defense in depth (log-injection safe).
    module AuditLog
      MAX_VALUE_LENGTH = 128
      MAX_PATH_LENGTH = 256

      module_function

      def emit(event:, result:, env: nil, detail: nil, extra: {})
        fields = [
          "[AuditLog]",
          "ts=#{Time.now.utc.strftime('%Y-%m-%dT%H:%M:%SZ')}",
          "event=#{sanitize(event, MAX_VALUE_LENGTH)}",
          "result=#{sanitize(result, MAX_VALUE_LENGTH)}"
        ]
        fields << "ip=#{sanitize(env['REMOTE_ADDR'], MAX_VALUE_LENGTH)}" if env && present?(env["REMOTE_ADDR"])
        fields << "method=#{sanitize(env['REQUEST_METHOD'], MAX_VALUE_LENGTH)}" if env && present?(env["REQUEST_METHOD"])
        fields << "path=#{sanitize_path(env['PATH_INFO'])}" if env && present?(env["PATH_INFO"])
        fields << "detail=#{sanitize(detail, MAX_VALUE_LENGTH)}" if present?(detail)
        Array(extra).each do |key, value|
          fields << "#{sanitize(key, MAX_VALUE_LENGTH)}=#{sanitize(value, MAX_VALUE_LENGTH)}" if present?(value)
        end
        line = PayloadSanitizer.redact_text(fields.join(" ")).to_s
        warn_safely(line)
        line
      rescue StandardError
        nil
      end

      def present?(value)
        !value.nil? && !value.to_s.strip.empty?
      end

      # Single-line, bounded rendering of an untrusted value: control
      # characters, whitespace (including CR/LF), and "=" become "_"
      # so a crafted Host/path/detail cannot forge extra log lines
      # or extra key=value fields within a single token.
      def sanitize(value, limit)
        text = value.to_s.dup.force_encoding(Encoding::UTF_8).scrub("_")
        text.gsub(/[\s\x00-\x1F\x7F=]/, "_")[0, limit].to_s
      end

      def sanitize_path(value)
        # PATH_INFO excludes the query string in Rack, but strip any
        # "?"-suffix defensively so tokens in query strings never log.
        sanitize(value.to_s.split("?", 2).first, MAX_PATH_LENGTH)
      end

      def warn_safely(line)
        return unless defined?(Rubik::Log) && Rubik::Log.respond_to?(:warn)

        begin
          Rubik::Log.warn(:web, line)
        rescue StandardError
          nil
        end
      end
    end

    # Rack middleware that audits security rejections (#65) without
    # changing any response. In generic mode it wraps the application
    # and logs 403 responses that were not already audited as host
    # rejections (in this codebase those are route_csrf failures,
    # which halt with an empty 403). In :host_authorization mode it
    # wraps Rack::Protection::HostAuthorization itself and logs only
    # rejections by that middleware: a sentinel app records whether
    # the request was admitted downstream, so a downstream 403
    # (e.g. CSRF) passing back through is never misclassified.
    class SecurityAuditMiddleware
      REACHED_KEY = "rubik.security_audit.reached_app"
      HOST_REJECTED_KEY = "rubik.security_audit.host_rejected"
      EMITTED_KEY = "rubik.security_audit.emitted"

      def initialize(app, mode: nil, permitted_hosts: nil)
        @mode = mode
        @app = if mode == :host_authorization
                 sentinel = lambda do |env|
                   env[REACHED_KEY] = true
                   app.call(env)
                 end
                 Rack::Protection::HostAuthorization.new(
                   sentinel, permitted_hosts: permitted_hosts, logging: false
                 )
               else
                 app
               end
      end

      def call(env)
        status, headers, body = @app.call(env)
        audit(env, status) if status == 403
        [status, headers, body]
      end

      private

      def audit(env, _status)
        if @mode == :host_authorization
          return if env[REACHED_KEY]

          env[HOST_REJECTED_KEY] = true
          env[EMITTED_KEY] = true
          AuditLog.emit(
            event: :host_validation_rejected, result: :deny, env: env,
            extra: { host: env["HTTP_HOST"], forwarded_host: env["HTTP_X_FORWARDED_HOST"] }
          )
        else
          return if env[EMITTED_KEY] || env[HOST_REJECTED_KEY]

          env[EMITTED_KEY] = true
          AuditLog.emit(event: :csrf_rejected, result: :deny, env: env)
        end
      rescue StandardError
        nil
      end
    end
  end
end
