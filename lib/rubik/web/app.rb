# frozen_string_literal: true

require "rack/protection/host_authorization"
require "rack/utils"
require "roda"
require "securerandom"

module Rubik
  module Web
    class App < Roda
      PERMITTED_LOOPBACK_HOSTS = ["localhost", "127.0.0.1", "[::1]", "::1"].freeze
      PUBLIC_ROOT = File.expand_path("../../../public", __dir__)
      DEFAULT_SSE_KEEPALIVE_INTERVAL = 15

      opts[:session_manager] = nil
      opts[:sse_keepalive_interval] = DEFAULT_SSE_KEEPALIVE_INTERVAL
      opts[:view_renderer] = ViewRenderer.new
      opts[:sessions_dir] = nil

      def self.build(session_manager:, sse_keepalive_interval: DEFAULT_SSE_KEEPALIVE_INTERVAL, sessions_dir: nil)
        Class.new(self) do
          opts[:session_manager] = session_manager
          opts[:sse_keepalive_interval] = sse_keepalive_interval
          opts[:sessions_dir] = sessions_dir
        end
      end

      def self.session_manager
        opts[:session_manager] ||= SessionManager.new(default_root_dir: Dir.pwd)
      end

      def self.history_service
        HistoryService.new(
          session_manager: session_manager,
          sessions_dir: opts[:sessions_dir]
        )
      end

      def self.view_renderer
        opts[:view_renderer] ||= ViewRenderer.new
      end

      use Rack::Protection::HostAuthorization, permitted_hosts: PERMITTED_LOOPBACK_HOSTS

      plugin :sessions,
             secret: SecureRandom.hex(64),
             cookie_options: { httponly: true, same_site: :lax }
      plugin :route_csrf,
             csrf_failure: :empty_403,
             require_request_specific_tokens: false,
             check_header: true
      plugin :streaming
      plugin :json
      plugin :json_parser, content_type_regexp: %r{\Aapplication/json\b}i
      plugin :public, root: PUBLIC_ROOT
      plugin :halt
      plugin :error_handler do |_error|
        response.status = 500
        response["content-type"] = "text/plain; charset=utf-8"
        "Internal Server Error"
      end

      route do |r|
        r.public
        check_csrf!

        r.root do
          r.get do
            response["content-type"] = "text/html; charset=utf-8"
            session = self.class.session_manager.default_session
            self.class.view_renderer.render_index(
              session: session,
              csrf_token: csrf_token,
              version: VERSION
            )
          end

          r.post do
            { status: "ok" }
          end
        end

        r.on "health" do
          r.get do
            { status: "ok", version: VERSION }
          end

          r.post do
            { status: "ok" }
          end
        end

        r.on "sessions" do
          r.is do
            r.get do
              { sessions: self.class.history_service.list_sessions }
            end
          end

          r.on String do |session_id|
            r.on "transcript" do
              r.get do
                self.class.history_service.read_transcript(session_id)
              rescue HistoryService::InvalidSessionIdError => e
                response.status = 400
                { error: e.message }
              rescue HistoryService::SessionNotFoundError => e
                response.status = 404
                { error: e.message }
              end
            end

            r.on "resume" do
              r.post do
                target_id = r.params["target_session_id"]
                source_id = r.params["source_session_id"]
                if target_id
                  target_session = self.class.session_manager[target_id]
                  unless target_session
                    response.status = 404
                    next { error: "Session not found" }
                  end
                  resolved_source = session_id
                elsif source_id
                  target_session = self.class.session_manager[session_id]
                  unless target_session
                    response.status = 404
                    next { error: "Session not found" }
                  end
                  resolved_source = source_id
                else
                  target_session = self.class.session_manager.default_session
                  resolved_source = session_id
                end

                self.class.history_service.resume(
                  target_session: target_session,
                  source_session_id: resolved_source
                )
              rescue HistoryService::InvalidSessionIdError => e
                response.status = 400
                { error: e.message }
              rescue HistoryService::SessionNotFoundError => e
                response.status = 404
                { error: e.message }
              rescue Session::TurnInProgressError
                response.status = 409
                { error: "Turn already in progress" }
              rescue Session::DisposedError
                response.status = 410
                { error: "Session disposed" }
              end
            end

            session = self.class.session_manager[session_id]
            unless session
              response.status = 404
              next { error: "Session not found" }
            end

            r.on "subagents" do
              r.get do
                { session_id: session.id, subagents: session.subagent_tracker.snapshot }
              end
            end

            r.on "models" do
              r.get do
                ModelService.new(session).list_models
              end
            end

            r.on "model" do
              r.post do
                ModelService.new(session).switch_model(
                  model: r.params["model"],
                  role: r.params["role"]
                )
              rescue ArgumentError => e
                response.status = 400
                { error: e.message }
              rescue Session::DisposedError
                response.status = 410
                { error: "Session disposed" }
              end
            end

            r.on "turns" do
              r.post do
                prompt = r.params["prompt"].to_s
                if prompt.strip.empty?
                  response.status = 422
                  next { error: "Prompt cannot be blank" }
                end

                begin
                  session.start_turn(
                    prompt,
                    model: r.params["model"],
                    plan_only: r.params["plan_only"] == true
                  )
                  response.status = 202
                  { status: "accepted", session_id: session.id }
                rescue Session::TurnInProgressError
                  response.status = 409
                  { error: "Turn already in progress" }
                rescue Session::DisposedError
                  response.status = 410
                  { error: "Session disposed" }
                end
              end
            end

            r.on "cancel" do
              r.post do
                cancelled = session.cancel_turn
                { session_id: session.id, cancelled: cancelled }
              end
            end

            r.on "approvals" do
              r.is do
                r.get do
                  { session_id: session.id, approvals: session.approval_broker.pending }
                end
              end

              r.on String do |approval_id|
                r.post do
                  result = session.approval_broker.resolve(
                    approval_id,
                    decision: r.params["decision"],
                    answer: r.params["answer"]
                  )
                  { session_id: session.id, approval: result }
                rescue ArgumentError => e
                  response.status = 400
                  { error: e.message }
                rescue ApprovalBroker::NotFoundError
                  response.status = 404
                  { error: "Approval not found" }
                rescue ApprovalBroker::AlreadyResolvedError
                  response.status = 409
                  { error: "Approval already resolved" }
                end
              end
            end

            r.on "events" do
              r.get do
                response["content-type"] = "text/event-stream; charset=utf-8"
                response["cache-control"] = "no-cache"
                response["x-accel-buffering"] = "no"

                broadcaster = session.broadcaster
                queue = broadcaster.subscribe
                keepalive = opts[:sse_keepalive_interval] || DEFAULT_SSE_KEEPALIVE_INTERVAL

                stream(loop: false) do |out|
                  out << Broadcaster.format_comment("connected")
                  loop do
                    event = queue.pop(timeout: keepalive)
                    if event.nil?
                      out << Broadcaster.format_comment("keepalive")
                    elsif event == Broadcaster::CLOSE_SENTINEL
                      break
                    else
                      out << Broadcaster.format_sse(event[:event], event[:data])
                    end
                  end
                rescue IOError, Errno::EPIPE, Errno::ECONNRESET
                  nil
                ensure
                  broadcaster.unsubscribe(queue)
                end
              end
            end

            r.on "buffer" do
              buffer_service = BufferService.new(session)

              r.is do
                r.get do
                  buffer_service.snapshot
                end
              end

              r.on "apply" do
                r.post do
                  paths = r.params["paths"]
                  force = r.params["force"] == true
                  result = buffer_service.apply(paths: paths, force: force)
                  response.status = result[:conflicts].empty? ? 200 : 409
                  result
                rescue Session::TurnInProgressError
                  response.status = 409
                  { error: "Turn already in progress" }
                rescue Session::DisposedError
                  response.status = 410
                  { error: "Session disposed" }
                rescue ArgumentError => e
                  response.status = 422
                  { error: e.message }
                end
              end

              r.on "discard" do
                r.post do
                  paths = r.params["paths"]
                  buffer_service.discard(paths: paths)
                rescue Session::TurnInProgressError
                  response.status = 409
                  { error: "Turn already in progress" }
                rescue Session::DisposedError
                  response.status = 410
                  { error: "Session disposed" }
                rescue ArgumentError => e
                  response.status = 422
                  { error: e.message }
                end
              end
            end
          end
        end
      end
    end
  end
end
