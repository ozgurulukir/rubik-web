# frozen_string_literal: true

require "digest"

module Rubik
  module Web
    # Cohesive Roda route helpers for /sessions/:id/* endpoints.
    module SessionRoutes
      private

      def route_sessions(req)
        req.is do
          req.get do
            { sessions: self.class.history_service.list_sessions }
          end

          req.post do
            handle_create_session
          end
        end

        req.on String do |session_id|
          route_session_history(req, session_id)

          session = self.class.session_manager[session_id]
          unless session
            response.status = 404
            next { error: "Session not found" }
          end

          route_active_session(req, session)
        end
      end

      def handle_create_session
        session = self.class.session_manager.create_and_activate
        response.status = 201
        { session_id: session.id, activated: true, status: session.status }
      rescue Session::TurnInProgressError
        response.status = 409
        { error: "Turn already in progress" }
      end

      def route_session_history(req, session_id)
        req.on "transcript" do
          req.get do
            self.class.history_service.read_transcript(session_id)
          rescue HistoryService::InvalidSessionIdError => e
            response.status = 400
            { error: e.message }
          rescue HistoryService::SessionNotFoundError => e
            response.status = 404
            { error: e.message }
          end
        end

        req.on "resume" do
          req.post { handle_resume(req, session_id) }
        end

        req.is do
          req.delete do
            handle_delete_session(session_id)
          end
        end
      end

      def handle_delete_session(session_id)
        self.class.history_service.delete_session(session_id)
      rescue HistoryService::InvalidSessionIdError => e
        response.status = 400
        { error: e.message }
      rescue HistoryService::SessionNotFoundError => e
        response.status = 404
        { error: e.message }
      rescue Session::TurnInProgressError
        response.status = 409
        { error: "Turn already in progress" }
      end

      def handle_resume(req, session_id)
        return handle_activate_resume(session_id) if req.params["activate"]

        target_session, resolved_source = resolve_resume_targets(req, session_id)
        unless target_session
          response.status = 404
          return { error: "Session not found" }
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

      def handle_activate_resume(source_id)
        self.class.history_service.read_transcript(source_id) # raises on invalid or unknown ids before any switch
        session, fresh = self.class.session_manager.activate(source_id)
        result = if fresh
                   self.class.history_service.resume(target_session: session, source_session_id: source_id)
                 else
                   { session_id: session.id, resumed_from: source_id, message_count: session.conversation_history.size }
                 end
        result.merge(activated: true)
      end

      def resolve_resume_targets(req, session_id)
        target_id = req.params["target_session_id"]
        source_id = req.params["source_session_id"]

        if target_id
          [self.class.session_manager[target_id], session_id]
        elsif source_id
          [self.class.session_manager[session_id], source_id]
        else
          [self.class.session_manager.default_session, session_id]
        end
      end

      def route_active_session(req, session)
        req.on "status" do
          req.get { session.status }
        end

        req.on "subagents" do
          req.get do
            {
              session_id: session.id,
              subagents: session.subagent_tracker.snapshot,
              live: session.subagent_tracker.live_snapshot(session.subagent_supervisor)
            }
          end
        end

        req.on "models" do
          req.get { ModelService.new(session).list_models }
        end

        req.on "model" do
          req.post { handle_model_switch(req, session) }
        end

        req.on "turns" do
          req.post { handle_start_turn(req, session) }
        end

        req.on "cancel" do
          req.post { { session_id: session.id, cancelled: session.cancel_turn } }
        end

        req.on "approvals" do
          route_session_approvals(req, session)
        end

        req.on "events" do
          req.get { stream_session_events(session) }
        end

        req.on "buffer" do
          route_session_buffer(req, session)
        end
      end

      def handle_model_switch(req, session)
        ModelService.new(session).switch_model(
          model: req.params["model"],
          role: req.params["role"]
        )
      rescue ArgumentError => e
        response.status = 400
        { error: e.message }
      rescue Session::DisposedError
        response.status = 410
        { error: "Session disposed" }
      end

      def handle_start_turn(req, session)
        prompt = req.params["prompt"].to_s
        if prompt.strip.empty?
          response.status = 422
          return { error: "Prompt cannot be blank" }
        end

        session.start_turn(
          prompt,
          model: req.params["model"],
          plan_only: req.params["plan_only"] == true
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

      def route_session_approvals(req, session)
        req.is do
          req.get { { session_id: session.id, approvals: session.approval_broker.pending } }
        end

        req.on String do |approval_id|
          req.post do
            result = session.approval_broker.resolve(
              approval_id,
              decision: req.params["decision"],
              answer: req.params["answer"]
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

      def stream_session_events(session)
        response["content-type"] = "text/event-stream; charset=utf-8"
        response["cache-control"] = "no-cache"
        response["x-accel-buffering"] = "no"

        broadcaster = session.broadcaster
        queue = broadcaster.subscribe
        keepalive = opts[:sse_keepalive_interval] || App::DEFAULT_SSE_KEEPALIVE_INTERVAL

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

      def route_session_buffer(req, session)
        buffer_service = BufferService.new(session)

        req.is do
          req.get do
            snapshot = buffer_service.snapshot
            etag = buffer_etag(snapshot)
            response["ETag"] = etag
            if req.env["HTTP_IF_NONE_MATCH"] == etag
              response.status = 304
              ""
            else
              snapshot
            end
          end
        end

        req.on "apply" do
          req.post do
            result = buffer_service.apply(paths: req.params["paths"], force: req.params["force"] == true)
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

        req.on "discard" do
          req.post do
            buffer_service.discard(paths: req.params["paths"])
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

      def buffer_etag(snapshot)
        stats = snapshot[:stats] || {}
        payload = [
          snapshot[:diff].to_s,
          Array(snapshot[:dirty_files]).join("\n"),
          stats.values.join(":")
        ].join("\n")
        %("#{Digest::SHA256.hexdigest(payload)}")
      end
    end
  end
end
