# frozen_string_literal: true

module Rubik
  module Web
    # Phase 3 htmx 4 partial routes for tool cards, messages, transcripts, composer turns/cancel, and models.
    module SessionPartialTimelineRoutes
      private

      def route_tool_card_partial(req, session)
        return partial_error_response(410, "Session disposed") if session.disposed?

        req.post do
          is_result = ["true", true].include?(req.params["is_result"])
          locals = PartialPresenters::Timeline.tool_card_locals(req.params, is_result: is_result)
          html_partial_response("tool_card", locals)
        end

        partial_error_response(404, "Partial not found")
      end

      def route_message_partial(req, session)
        return partial_error_response(410, "Session disposed") if session.disposed?

        req.post do
          role = req.params["role"].to_s
          role = "notice" unless ["user", "assistant", "notice"].include?(role)
          locals = PartialPresenters::Timeline.message_locals(
            role: role,
            content: req.params["content"],
            kind: req.params["kind"]
          )
          html_partial_response("message", locals)
        end

        partial_error_response(404, "Partial not found")
      end

      def route_transcript_partial(req, session)
        return partial_error_response(410, "Session disposed") if session.disposed?

        req.get do
          target_id = req.params["target"].to_s
          target_id = session.id if target_id.empty?
          data = self.class.history_service.read_transcript(target_id, root_dir: session.root_dir)
          locals = PartialPresenters::Timeline.transcript_locals(session, data[:messages])
          locals[:is_preview] = target_id != session.id
          locals[:preview_session_id] = target_id
          html_partial_response("transcript", locals)
        rescue HistoryService::SessionNotFoundError => e
          partial_error_response(404, e)
        rescue TranscriptReader::LimitExceededError => e
          partial_error_response(422, e)
        rescue HistoryService::InvalidSessionIdError, ArgumentError => e
          partial_error_response(400, e)
        end

        partial_error_response(404, "Partial not found")
      end

      def route_models_partial(req, session)
        return partial_error_response(410, "Session disposed") if session.disposed?

        req.get do
          locals = PartialPresenters::Timeline.model_menu_locals(session)
          html_partial_response("model_menu", locals)
        end

        partial_error_response(404, "Partial not found")
      end

      def route_model_switch_partial(req, session)
        return partial_error_response(410, "Session disposed") if session.disposed?

        req.post do
          data = ModelService.new(session).switch_model(
            model: req.params["model"],
            role: req.params["role"]
          )
          locals = PartialPresenters::Timeline.model_menu_locals(session, model_data: data)
          write_hx_trigger(
            "rubik:toast" => toast_payload("Model switched to #{locals[:active_model]}", "info"),
            "rubik:model-switched" => { active_model: locals[:active_model], active_role: locals[:active_role] }
          )
          html_partial_response("model_menu", locals)
        rescue Session::DisposedError
          partial_error_response(410, "Session disposed")
        rescue ArgumentError, Rubik::Error => e
          write_hx_trigger("rubik:toast" => toast_payload(e, "error"))
          locals = PartialPresenters::Timeline.model_menu_locals(session)
          html_partial_response("model_menu", locals, status: 422)
        end

        partial_error_response(404, "Partial not found")
      end

      def route_turns_partial(req, session)
        return partial_error_response(410, "Session disposed") if session.disposed?

        req.post do
          prompt = req.params["prompt"].to_s
          return partial_turn_error(422, "Prompt cannot be blank") if prompt.strip.empty?

          goal_mode = ["true", true].include?(req.params["goal_mode"])
          plan_only = ["true", true].include?(req.params["plan_only"])
          if goal_mode
            session.start_goal(prompt, model: req.params["model"], steps: req.params["steps"])
          else
            session.start_turn(prompt, model: req.params["model"], plan_only: plan_only)
          end

          response.status = 202
          write_html_headers
          write_hx_trigger("rubik:turn-accepted" => { session_id: session.id, goal_mode: goal_mode })
          ""
        rescue Session::DisposedError
          partial_error_response(410, "Session disposed")
        rescue Session::TurnInProgressError
          partial_turn_error(409, "Turn already in progress")
        rescue ArgumentError, Rubik::Error => e
          partial_turn_error(422, e)
        end

        partial_error_response(404, "Partial not found")
      end

      def route_cancel_partial(req, session)
        return partial_error_response(410, "Session disposed") if session.disposed?

        req.post do
          cancelled = session.cancel_turn
          response.status = 200
          write_html_headers
          write_hx_trigger("rubik:turn-cancel-result" => { cancelled: cancelled })
          ""
        end

        partial_error_response(404, "Partial not found")
      end

      def partial_turn_error(status, message)
        safe = PayloadSanitizer.error_message_for(message)
        response.status = status
        write_html_headers
        write_hx_trigger(
          "rubik:toast" => toast_payload(safe, "error"),
          "rubik:turn-rejected" => { status: status, error: safe }
        )
        ""
      end
    end
  end
end
