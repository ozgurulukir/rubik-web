# frozen_string_literal: true

module Rubik
  module Web
    # Cohesive Roda route helpers for /sessions/:id/* endpoints.
    module SessionRoutes
      include SessionPartialRoutes
      include SessionResourceRoutes

      private

      def route_sessions(req)
        req.is do
          req.get { { sessions: self.class.history_service.list_sessions } }
          req.post { handle_create_session }
        end

        req.on String do |session_id|
          route_session_history(req, session_id)

          session = self.class.session_manager[session_id]
          next session_error_response(req, 404, "Session not found") unless session
          next session_error_response(req, 410, "Session disposed") if session.disposed?

          route_active_session(req, session)
        end
      end

      def handle_create_session
        with_session_errors do
          session = self.class.session_manager.create_and_activate
          response.status = 201
          { session_id: session.id, activated: true, status: session.status }
        end
      end

      def route_session_history(req, session_id)
        req.on "transcript" do
          req.get do
            with_session_errors { self.class.history_service.read_transcript(session_id) }
          end
        end

        req.on "resume" do
          req.post { handle_resume(req, session_id) }
        end

        req.on "activate" do
          req.post { handle_activate_session_endpoint(session_id) }
        end

        req.is do
          req.get { handle_render_session_shell(session_id) }
          req.delete { handle_delete_session(session_id) }
        end
      end

      def handle_render_session_shell(session_id)
        session = self.class.session_manager[session_id]
        return error_response(404, "Session not found") unless session
        return error_response(410, "Session disposed") if session.disposed?

        response["content-type"] = "text/html; charset=utf-8"
        response["cache-control"] = "no-store"
        self.class.view_renderer.render_index(session: session, csrf_token: csrf_token)
      end

      def handle_delete_session(session_id)
        with_session_errors { self.class.history_service.delete_session(session_id) }
      end

      def handle_resume(req, session_id)
        with_session_errors do
          return handle_activate_resume(session_id) if req.params["activate"]

          target_session, resolved_source = resolve_resume_targets(req, session_id)
          return error_response(404, "Session not found") unless target_session

          self.class.history_service.resume(
            target_session: target_session,
            source_session_id: resolved_source
          )
        end
      end

      def handle_activate_session_endpoint(session_id)
        with_session_errors { handle_activate_session(session_id) }
      end

      # Real reattach for a live parked session: SessionManager#activate switches
      # the default pointer under its lock without booting a copy or disposing
      # other sessions, so conversations, SSE broadcasters, and staged buffers
      # stay intact. Persisted/evicted/unknown ids are not reattachable here;
      # they use the fresh-copy resume path.
      def handle_activate_session(target_id)
        target = self.class.session_manager[target_id]
        raise HistoryService::SessionNotFoundError, "Session '#{target_id}' not found." unless target
        raise Session::DisposedError, "Session disposed" if target.disposed?

        session, fresh = self.class.session_manager.activate(target.id, create_if_missing: false)
        raise Session::DisposedError, "Session disposed" if fresh

        { session_id: session.id, activated: true, reattached: !fresh, status: session.status }
      end

      def handle_activate_resume(source_id)
        self.class.history_service.read_transcript(source_id) # raises on invalid or unknown ids before any switch
        current = self.class.session_manager.default_session
        previous_id = current.id
        session = self.class.session_manager.create_and_activate(root_dir: current.root_dir)
        result = begin
          self.class.history_service.resume(target_session: session, source_session_id: source_id)
        rescue StandardError
          begin
            self.class.session_manager.delete(session.id)
          ensure
            self.class.session_manager.activate(previous_id)
          end
          raise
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

        req.on "tasks" do
          req.get { DiagnosticsService.new(session).tasks }
        end

        req.on "dmesg" do
          req.get { DiagnosticsService.new(session).dmesg(limit: req.params["limit"]) }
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

        req.on "goals" do
          req.on "cancel" do
            req.post { { session_id: session.id, cancelled: session.cancel_turn } }
          end

          req.is do
            req.post { handle_start_goal(req, session) }
            req.get { handle_goal_status(session) }
          end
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

        req.on "partials" do
          route_session_partials(req, session)
          partial_error_response(404, "Partial not found")
        end

        req.on "quality_actions" do
          req.post do
            with_session_errors(argument_error_status: 422) do
              QualityActionService.new(session).run(
                req.params["action"],
                paths: req.params["paths"]
              )
            end
          end
        end
      end

      def handle_model_switch(req, session)
        with_session_errors do
          ModelService.new(session).switch_model(
            model: req.params["model"],
            role: req.params["role"]
          )
        end
      end

      def handle_start_turn(req, session)
        prompt = req.params["prompt"].to_s
        return error_response(422, "Prompt cannot be blank") if prompt.strip.empty?

        with_session_errors do
          session.start_turn(
            prompt,
            model: req.params["model"],
            plan_only: ["true", true].include?(req.params["plan_only"])
          )
          response.status = 202
          { status: "accepted", session_id: session.id }
        end
      end

      def handle_start_goal(req, session)
        goal = (req.params["goal"] || req.params["prompt"]).to_s
        return error_response(422, "Goal cannot be blank") if goal.strip.empty?

        with_session_errors(argument_error_status: 422) do
          session.start_goal(goal, model: req.params["model"], steps: req.params["steps"])
          response.status = 202
          { status: "accepted", session_id: session.id, goal: PayloadSanitizer.redact_text(goal) }
        end
      end

      def handle_goal_status(session)
        PayloadSanitizer.sanitize(
          active: session.goal_active?,
          goal_state: session.goal_snapshot,
          ledger_enabled: !session.context.get(Rubik::Coeffects::GOAL_LEDGER).nil?
        ).merge(session_id: session.id)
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

      def with_session_errors(argument_error_status: 400)
        yield
      rescue ArgumentError => e
        error_response(argument_error_status, e)
      rescue HistoryService::SessionNotFoundError => e
        error_response(404, e)
      rescue TranscriptReader::LimitExceededError => e
        error_response(422, e)
      rescue ApprovalBroker::NotFoundError
        error_response(404, "Approval not found")
      rescue ApprovalBroker::AlreadyResolvedError
        error_response(409, "Approval already resolved")
      rescue Session::TurnInProgressError
        error_response(409, "Turn already in progress")
      rescue Session::DisposedError
        error_response(410, "Session disposed")
      rescue SessionManager::SessionLimitError
        error_response(429, "Too many sessions")
      rescue SessionManager::ShutdownError
        error_response(503, "Server shutting down")
      rescue HistoryService::InvalidSessionIdError, Rubik::Error => e
        error_response(400, e)
      end

      def error_response(status, message)
        response.status = status
        { error: PayloadSanitizer.error_message_for(message) }
      end

      def session_error_response(req, status, message)
        return partial_error_response(status, message) if partial_endpoint?(req)

        error_response(status, message)
      end
    end
  end
end
