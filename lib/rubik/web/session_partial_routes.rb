# frozen_string_literal: true

require "json"

module Rubik
  module Web
    # HTML partial endpoints for /sessions/:id/partials/* (htmx 4).
    # Keeps existing JSON endpoints untouched while reusing service logic.
    module SessionPartialRoutes
      include SessionPartialHistoryRoutes
      include SessionPartialPanelRoutes
      include SessionPartialTimelineRoutes

      private

      def route_session_partials(req, session)
        req.on "buffer_recovery" do
          route_buffer_recovery_partial(req, session)
        end

        req.on "history" do
          route_history_partial(req, session)
        end

        req.on "sessions" do
          req.on "new" do
            req.is do
              req.post { handle_partial_new_session(session) }
              partial_error_response(404, "Partial not found")
            end

            partial_error_response(404, "Partial not found")
          end

          partial_error_response(404, "Partial not found")
        end

        req.on "subagents" do
          req.get do
            return partial_error_response(410, "Session disposed") if session.disposed?

            handle_get_subagents_partial(req, session)
          end

          partial_error_response(404, "Partial not found")
        end

        req.on "approvals" do
          route_approvals_partial(req, session)
        end

        req.on "quality_actions" do
          route_quality_actions_partial(req, session)
        end

        req.on "goal" do
          route_goal_partial(req, session)
        end

        req.on "buffer" do
          route_buffer_panel_partial(req, session)
        end

        req.on "tool_card" do
          route_tool_card_partial(req, session)
        end

        req.on "message" do
          route_message_partial(req, session)
        end

        req.on "transcript" do
          route_transcript_partial(req, session)
        end

        req.on "models" do
          route_models_partial(req, session)
        end

        req.on "model" do
          route_model_switch_partial(req, session)
        end

        req.on "turns" do
          route_turns_partial(req, session)
        end

        req.on "cancel" do
          route_cancel_partial(req, session)
        end

        req.is String do |partial_name|
          req.get do
            return partial_error_response(410, "Session disposed") if session.disposed?

            handle_get_partial(req, session, partial_name)
          end

          partial_error_response(404, "Partial not found")
        end

        req.is do
          partial_error_response(404, "Partial not found")
        end
      end

      def handle_get_partial(req, session, partial_name)
        case partial_name
        when "tasks"
          locals = PartialPresenters.tasks_locals(session)
          write_hx_trigger("rubik:tasks-updated" => { running: locals[:running], total: locals[:total] })
          html_partial_response("tasks", locals)
        when "dmesg"
          locals = PartialPresenters.dmesg_locals(session, limit: req.params["limit"])
          html_partial_response("dmesg", locals)
        else
          html = render_session_partial(partial_name, session)
          return partial_error_response(404, "Partial not found") unless html

          write_html_headers
          html
        end
      end

      def route_buffer_recovery_partial(req, session)
        return partial_error_response(410, "Session disposed") if session.disposed?

        req.is do
          req.get do
            with_buffer_recovery_errors(session) do
              locals = PartialPresenters.buffer_recovery_locals(session, selected_snapshot_id: req.params["snapshot_id"])
              html_partial_response("buffer_recovery", locals)
            end
          end

          partial_error_response(404, "Partial not found")
        end

        req.on "undo" do
          req.post { handle_buffer_recovery_undo(session) }
          partial_error_response(404, "Partial not found")
        end

        req.on "rollback" do
          req.post { handle_buffer_recovery_rollback(req, session) }
          partial_error_response(404, "Partial not found")
        end

        req.on "auto_apply" do
          req.post { handle_buffer_recovery_auto_apply(req, session) }
          partial_error_response(404, "Partial not found")
        end

        partial_error_response(404, "Partial not found")
      end

      def handle_buffer_recovery_undo(session)
        with_buffer_recovery_errors(session) do
          result = BufferService.new(session).undo
          restored = result[:restored] == true
          triggers = {
            "rubik:toast" => toast_payload(
              restored ? "Restored previous snapshot" : "No snapshots to undo",
              restored ? "success" : "warning"
            )
          }
          triggers["rubik:buffer-refresh"] = {} if restored
          write_hx_trigger(triggers)
          render_buffer_recovery_state(session)
        end
      end

      def handle_buffer_recovery_rollback(req, session)
        snapshot_id = req.params["snapshot_id"].to_s
        with_buffer_recovery_errors(session) do
          result = BufferService.new(session).rollback(snapshot_id)
          restored = result[:restored] == true
          triggers = {
            "rubik:toast" => toast_payload(
              restored ? "Rolled back to #{snapshot_id}" : "Snapshot not found",
              restored ? "success" : "error"
            )
          }
          triggers["rubik:buffer-refresh"] = {} if restored
          write_hx_trigger(triggers)
          render_buffer_recovery_state(session, status: restored ? 200 : 404)
        end
      end

      def handle_buffer_recovery_auto_apply(req, session)
        with_buffer_recovery_errors(session) do
          mode = session.set_auto_apply_mode!(req.params["mode"])
          message = mode == "manual" ? "Auto-apply set to manual" : "Auto-apply set to #{mode}"
          write_hx_trigger("rubik:toast" => toast_payload(message, "success"))
          render_buffer_recovery_state(session)
        end
      end

      def with_buffer_recovery_errors(session)
        yield
      rescue Session::DisposedError
        partial_error_response(410, "Session disposed")
      rescue Session::TurnInProgressError => e
        recovery_error_html(session, 409, e)
      rescue ArgumentError => e
        recovery_error_html(session, 422, e)
      rescue Rubik::Error => e
        recovery_error_html(session, 400, e)
      end

      def recovery_error_html(session, status, message)
        write_hx_trigger("rubik:toast" => toast_payload(message, "error"))
        render_buffer_recovery_state(session, status: status, tolerate_invalid_snapshots: true)
      end

      def render_buffer_recovery_state(session, status: 200, tolerate_invalid_snapshots: false)
        locals = PartialPresenters.buffer_recovery_locals(
          session,
          tolerate_invalid_snapshots: tolerate_invalid_snapshots
        )
        html_partial_response("buffer_recovery", locals, status: status)
      end

      def html_partial_response(name, locals, status: 200)
        response.status = status
        write_html_headers
        self.class.view_renderer.render_partial(name, locals)
      end

      # htmx 4 swaps 4xx/5xx response bodies into the DOM by default. Partial
      # endpoints must never return the JSON hash produced by :json on error
      # paths; send an empty HTML body with an escaped toast trigger instead.
      def partial_error_response(status, message)
        response.status = status
        write_html_headers
        write_hx_trigger("rubik:toast" => toast_payload(message, "error", escape: true))
        ""
      end

      def partial_endpoint?(req)
        req.path_info.split("/")[3] == "partials"
      end

      def write_html_headers
        response["content-type"] = "text/html; charset=utf-8"
        response["cache-control"] = "no-store"
      end

      def render_session_partial(partial_name, session)
        locals = partial_locals(partial_name, session)
        return nil unless locals

        self.class.view_renderer.render_partial(partial_name, locals)
      rescue ViewRenderer::UnknownPartialError
        nil
      end

      def partial_locals(partial_name, session)
        return nil unless partial_name == "session_badge"

        {
          session_id: session.id,
          workspace_name: File.basename(session.root_dir.to_s),
          active_model: self.class.view_renderer.resolve_active_model(session)
        }
      end

      def toast_payload(message, kind, escape: false)
        safe = PayloadSanitizer.error_message_for(message, limit: 300).gsub(/[[:cntrl:]]/, " ")
        safe = Rack::Utils.escape_html(safe) if escape
        { message: safe, kind: kind }
      end

      def write_hx_trigger(events)
        response["hx-trigger"] = JSON.generate(events, ascii_only: true)
      end
    end
  end
end
