# frozen_string_literal: true

require "rack/protection/host_authorization"
require "rack/utils"
require "roda"
require "securerandom"
require_relative "content_security_policy"
require_relative "audit_log"
require_relative "request_size_limit"
require_relative "request_scheme"

module Rubik
  module Web
    class App < Roda
      include SessionRoutes

      PERMITTED_LOOPBACK_HOSTS = ["localhost", "127.0.0.1", "[::1]", "::1"].freeze
      PUBLIC_ROOT = File.expand_path("../../../public", __dir__)
      DEFAULT_SSE_KEEPALIVE_INTERVAL = 15

      opts[:session_manager] = nil
      opts[:sse_keepalive_interval] = DEFAULT_SSE_KEEPALIVE_INTERVAL
      opts[:view_renderer] = ViewRenderer.new
      opts[:sessions_dir] = nil
      opts[:max_request_bytes] = RequestSizeLimit::DEFAULT_LIMIT

      class RodaRequest
        # Roda's sessions plugin consults #ssl? to decide whether the
        # roda.session cookie gets Secure. Rack's default #ssl? trusts
        # X-Forwarded-Proto unconditionally, so use the trusted scheme
        # published by BrowserAuth (default: ignore forwarded headers).
        def ssl?
          RequestScheme.https?(env)
        end
      end

      def self.build(session_manager:, sse_keepalive_interval: DEFAULT_SSE_KEEPALIVE_INTERVAL,
                     sessions_dir: nil, permitted_hosts: PERMITTED_LOOPBACK_HOSTS,
                     max_request_bytes: RequestSizeLimit::DEFAULT_LIMIT)
        hosts = Array(permitted_hosts).map { |host| host.to_s.strip }.reject(&:empty?).uniq.freeze
        if hosts.empty?
          raise ArgumentError,
                "Cannot build app because permitted_hosts is empty. " \
                "To fix, pass a non-empty permitted_hosts list such as #{PERMITTED_LOOPBACK_HOSTS.inspect}."
        end
        RequestSizeLimit.validate_max_bytes!(max_request_bytes)
        Class.new(self) do
          opts[:session_manager] = session_manager
          opts[:sse_keepalive_interval] = sse_keepalive_interval
          opts[:sessions_dir] = sessions_dir
          opts[:max_request_bytes] = max_request_bytes
          @middleware = @middleware.reject { |entry| entry.first.first == SecurityAuditMiddleware }
          @middleware = @middleware.reject { |entry| entry.first.first == RequestSizeLimit }
          use RequestSizeLimit, max_bytes: max_request_bytes
          use SecurityAuditMiddleware, mode: :host_authorization, permitted_hosts: hosts
          use SecurityAuditMiddleware
        end
      end

      def self.session_manager
        opts[:session_manager] ||= SessionManager.new(default_root_dir: Dir.pwd)
      end

      def self.history_service
        HistoryService.new(
          session_manager: session_manager,
          root_dir: session_manager.default_root_dir,
          config: session_manager.default_config,
          sessions_dir: opts[:sessions_dir]
        )
      end

      def self.view_renderer
        opts[:view_renderer] ||= ViewRenderer.new
      end

      use RequestSizeLimit, max_bytes: RequestSizeLimit::DEFAULT_LIMIT
      use SecurityAuditMiddleware, mode: :host_authorization, permitted_hosts: PERMITTED_LOOPBACK_HOSTS
      # Inner audit wrap: CSRF rejections halt with an empty 403 from
      # route_csrf inside the Roda app (#65). This middleware sits
      # inside HostAuthorization's sentinel, so its 403s are seen by
      # the outer host-audit layer, which skips already-emitted events.
      use SecurityAuditMiddleware

      plugin :default_headers,
             "x-content-type-options" => "nosniff",
             "x-frame-options" => "DENY",
             "referrer-policy" => "no-referrer",
             "content-security-policy" => ContentSecurityPolicy::VALUE
      plugin :sessions,
             secret: SecureRandom.hex(64),
             cookie_options: { httponly: true, same_site: :lax }
      plugin :route_csrf,
             csrf_failure: :empty_403,
             require_request_specific_tokens: false,
             check_header: true
      plugin :streaming
      plugin :all_verbs
      plugin :json
      plugin :json_parser, content_type_regexp: %r{\Aapplication/json\b}i, wrap: :unless_hash
      # Cache policy for JS/CSS: entry files (app.js/app.css/vendor) carry
      # ?v=<asset_version> in index.erb, and asset_version digests every
      # file under public/, so any submodule change busts the entry URL.
      # Submodules themselves (js/*.js, css/*.css) are reached only via
      # relative ES-module/@import specifiers that cannot carry ?v=, so
      # they must revalidate on every load instead of serving stale code
      # next to a fresh entry (max-age=0 => conditional GET, cheap 304 on
      # loopback). Adding ?v= per-module would need every import specifier
      # rewritten and risks loading the same module twice (versioned vs
      # bare URL = distinct module instances), so revalidation is the
      # policy that fits the zero-build module graph.
      plugin :public, root: PUBLIC_ROOT, headers: { "cache-control" => "public, max-age=0, must-revalidate" }
      plugin :halt
      plugin :error_handler do |error|
        backtrace = Array(error.backtrace).first(5).map { |line| PayloadSanitizer.redact_text(line.to_s) }.join("\n  ")
        warn "[rubik-web] Unhandled #{error.class}: #{PayloadSanitizer.redact_error_message(error)}\n  #{backtrace}"
        response.status = 500
        response["content-type"] = "text/plain; charset=utf-8"
        "Internal Server Error"
      end

      route do |r|
        r.public
        check_csrf!

        r.root do
          r.get { handle_root }
        end

        r.on "health" do
          r.get do
            { status: "ok", version: VERSION }
          end
        end

        r.on "sessions" do
          route_sessions(r)
        end

        r.on "workspaces", String, "sessions", String do |workspace_id, session_id|
          r.get do
            render_workspace_session(workspace_id, session_id)
          end
        end
      end

      def handle_root
        session = self.class.session_manager.default_session
        response["content-type"] = "text/html; charset=utf-8"
        self.class.view_renderer.render_index(
          session: session,
          csrf_token: csrf_token
        )
      rescue SessionManager::SessionLimitError
        error_response(429, "Too many sessions")
      rescue SessionManager::ShutdownError
        error_response(503, "Server shutting down")
      end

      def render_workspace_session(workspace_id, session_id)
        session = self.class.session_manager[session_id]
        return error_response(404, "Session not found") unless session
        return error_response(410, "Session disposed") if session.disposed?
        return error_response(404, "Workspace not found") unless SessionManager.workspace_id_for(session.root_dir) == workspace_id

        response["content-type"] = "text/html; charset=utf-8"
        response["cache-control"] = "no-store"
        self.class.view_renderer.render_index(session: session, csrf_token: csrf_token)
      end
    end
  end
end
