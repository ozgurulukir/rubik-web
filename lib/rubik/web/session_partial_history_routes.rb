# frozen_string_literal: true

module Rubik
  module Web
    # Phase 2 htmx 4 partial routes for history, session creation/resume, and subagents.
    module SessionPartialHistoryRoutes
      private

      def route_history_partial(req, session)
        return partial_error_response(410, "Session disposed") if session.disposed?

        req.is do
          req.get { render_history_partial(req, session) }
          partial_error_response(404, "Partial not found")
        end

        req.on String do |target_id|
          req.on "resume" do
            req.is do
              req.post { handle_partial_resume_session(session, target_id) }
              partial_error_response(404, "Partial not found")
            end

            partial_error_response(404, "Partial not found")
          end

          req.on "activate" do
            req.is do
              req.post { handle_partial_activate_session(session, target_id) }
              partial_error_response(404, "Partial not found")
            end

            partial_error_response(404, "Partial not found")
          end

          req.is do
            req.delete { handle_partial_delete_session(req, session, target_id) }
            partial_error_response(404, "Partial not found")
          end

          partial_error_response(404, "Partial not found")
        end

        partial_error_response(404, "Partial not found")
      end

      def render_history_partial(req, session, status: 200, triggers: nil)
        locals = PartialPresenters::Sessions.history_locals(
          session: session,
          history_service: self.class.history_service,
          query: req.params["q"],
          viewing_id: req.params["viewing"]
        )
        write_hx_trigger(triggers) if triggers
        html_partial_response("history", locals, status: status)
      end

      def handle_partial_new_session(session)
        return partial_error_response(410, "Session disposed") if session.disposed?

        with_partial_action_errors do
          created = self.class.session_manager.create_and_activate
          response["hx-redirect"] = "/sessions/#{created.id}"
          write_html_headers
          ""
        end
      end

      def handle_partial_resume_session(session, target_id)
        return partial_error_response(410, "Session disposed") if session.disposed?

        with_partial_action_errors do
          result = handle_activate_resume(target_id)
          response["hx-redirect"] = "/sessions/#{result[:session_id]}"
          write_html_headers
          ""
        end
      end

      def handle_partial_activate_session(session, target_id)
        return partial_error_response(410, "Session disposed") if session.disposed?

        with_partial_action_errors do
          result = handle_activate_session(target_id)
          response["hx-redirect"] = "/sessions/#{result[:session_id]}"
          write_html_headers
          ""
        end
      end

      def handle_partial_delete_session(req, session, target_id)
        return partial_error_response(410, "Session disposed") if session.disposed?

        self.class.history_service.delete_session(target_id)
        if target_id == session.id || target_id == req.params["viewing"].to_s
          response["hx-redirect"] = "/"
          write_hx_trigger("rubik:toast" => toast_payload("Conversation deleted", "info"))
          write_html_headers
          ""
        else
          render_history_partial(req, session, triggers: { "rubik:toast" => toast_payload("Conversation deleted", "info") })
        end
      rescue HistoryService::SessionNotFoundError => e
        render_history_partial(req, session, status: 404, triggers: { "rubik:toast" => toast_payload(e, "error") })
      rescue Session::TurnInProgressError => e
        render_history_partial(req, session, status: 409, triggers: { "rubik:toast" => toast_payload(e, "error") })
      rescue Session::DisposedError
        partial_error_response(410, "Session disposed")
      rescue HistoryService::InvalidSessionIdError, ArgumentError, Rubik::Error => e
        render_history_partial(req, session, status: 400, triggers: { "rubik:toast" => toast_payload(e, "error") })
      end

      def handle_get_subagents_partial(req, session)
        locals = PartialPresenters::Subagents.locals(session, selected_id: req.params["selected"])
        write_hx_trigger(
          "rubik:subagents-updated" => { running: locals[:running], total: locals[:total] }
        )
        html_partial_response("subagents", locals)
      end

      def with_partial_action_errors
        yield
      rescue HistoryService::SessionNotFoundError => e
        write_hx_trigger("rubik:toast" => toast_payload(e, "error"))
        response.status = 404
        write_html_headers
        ""
      rescue Session::TurnInProgressError => e
        write_hx_trigger("rubik:toast" => toast_payload(e, "error"))
        response.status = 409
        write_html_headers
        ""
      rescue Session::DisposedError
        partial_error_response(410, "Session disposed")
      rescue SessionManager::SessionLimitError, SessionManager::ShutdownError => e
        write_hx_trigger("rubik:toast" => toast_payload(e, "error"))
        response.status = e.is_a?(SessionManager::SessionLimitError) ? 429 : 503
        write_html_headers
        ""
      rescue TranscriptReader::LimitExceededError => e
        write_hx_trigger("rubik:toast" => toast_payload(e, "error"))
        response.status = 422
        write_html_headers
        ""
      rescue HistoryService::InvalidSessionIdError, ArgumentError, Rubik::Error => e
        write_hx_trigger("rubik:toast" => toast_payload(e, "error"))
        response.status = 400
        write_html_headers
        ""
      end
    end
  end
end
