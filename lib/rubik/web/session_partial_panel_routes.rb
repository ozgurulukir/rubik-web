# frozen_string_literal: true

require "json"

module Rubik
  module Web
    # Phase 2 htmx 4 partial routes for approvals, quality actions, goal banner, and buffer panel.
    module SessionPartialPanelRoutes
      private

      def route_approvals_partial(req, session)
        return partial_error_response(410, "Session disposed") if session.disposed?

        req.on String do |approval_id|
          req.is do
            req.get { handle_get_approval_partial(session, approval_id) }
            req.post { handle_resolve_approval_partial(req, session, approval_id) }
            partial_error_response(404, "Partial not found")
          end

          partial_error_response(404, "Partial not found")
        end

        partial_error_response(404, "Partial not found")
      end

      def handle_get_approval_partial(session, approval_id)
        entry = session.approval_broker.pending.find { |item| item[:id].to_s == approval_id.to_s }
        return partial_error_response(404, "Approval not found") unless entry

        html_partial_response("approval_card", PartialPresenters::Panels.approval_card_locals(session, entry))
      end

      def handle_resolve_approval_partial(req, session, approval_id)
        entry = session.approval_broker.pending.find { |item| item[:id].to_s == approval_id.to_s }
        decision = req.params["decision"].to_s
        answer = extract_approval_answer(req.params)

        resolved = session.approval_broker.resolve(approval_id, decision: decision, answer: answer)
        card_entry = entry || { id: approval_id, kind: "approval", title: "Resolved request" }
        html_partial_response("approval_card", PartialPresenters::Panels.approval_card_locals(session, card_entry, resolved: resolved))
      rescue ApprovalBroker::AlreadyResolvedError
        card_entry = entry || { id: approval_id, kind: "approval", title: "Resolved request" }
        locals = PartialPresenters::Panels.approval_card_locals(session, card_entry, resolved: { decision: "resolved", answer: nil })
        write_hx_trigger("rubik:toast" => toast_payload("Approval already resolved", "warning"))
        html_partial_response("approval_card", locals, status: 409)
      rescue ApprovalBroker::NotFoundError
        partial_error_response(404, "Approval not found")
      rescue ArgumentError => e
        return partial_error_response(422, e) unless entry

        html_partial_response("approval_card", PartialPresenters::Panels.approval_card_locals(session, entry, error: e), status: 422)
      end

      def extract_approval_answer(params)
        raw = params["answer"]
        return nil if raw.nil?
        return JSON.generate(Array(raw).map(&:to_s)) if raw.is_a?(Array)

        raw.to_s
      end

      def route_quality_actions_partial(req, session)
        return partial_error_response(410, "Session disposed") if session.disposed?

        req.is do
          req.get { html_partial_response("quality_actions", PartialPresenters::Panels.quality_actions_locals) }
          req.post { handle_run_quality_action_partial(req, session) }
          partial_error_response(404, "Partial not found")
        end

        partial_error_response(404, "Partial not found")
      end

      def handle_run_quality_action_partial(req, session)
        result = QualityActionService.new(session).run(req.params["action"], paths: extract_path_params(req.params))
        triggers = {
          "rubik:buffer-refresh" => {},
          "rubik:refresh-buffer-recovery" => {},
          "rubik:refresh-buffer-panel" => {},
          "rubik:quality-completed" => { action: result[:action].to_s, ok: result[:ok] == true, exit_code: result[:exit_code] }
        }
        write_hx_trigger(triggers)
        html_partial_response("quality_actions", PartialPresenters::Panels.quality_actions_locals(result))
      rescue Session::DisposedError
        partial_error_response(410, "Session disposed")
      rescue Session::TurnInProgressError => e
        quality_action_error_response(409, e)
      rescue ArgumentError, Rubik::Error => e
        quality_action_error_response(422, e)
      end

      def quality_action_error_response(status, message)
        response.status = status
        write_html_headers
        response["hx-reswap"] = "none"
        write_hx_trigger("rubik:toast" => toast_payload(message, "error"), "rubik:quality-completed" => { ok: false })
        ""
      end

      def route_goal_partial(req, session)
        return partial_error_response(410, "Session disposed") if session.disposed?

        req.is do
          req.get { html_partial_response("goal_banner", PartialPresenters::Panels.goal_banner_locals(session)) }
          partial_error_response(404, "Partial not found")
        end

        req.on "cancel" do
          req.post do
            cancelled = session.cancel_turn
            write_hx_trigger("rubik:toast" => toast_payload(cancelled ? "Stopping goal…" : "No active goal", cancelled ? "info" : "warning"))
            html_partial_response("goal_banner", PartialPresenters::Panels.goal_banner_locals(session))
          end

          partial_error_response(404, "Partial not found")
        end

        partial_error_response(404, "Partial not found")
      end

      def route_buffer_panel_partial(req, session)
        return partial_error_response(410, "Session disposed") if session.disposed?

        req.is do
          req.get { render_buffer_panel(session) }
          partial_error_response(404, "Partial not found")
        end

        req.on "apply" do
          req.post { handle_buffer_panel_apply(req, session) }
          partial_error_response(404, "Partial not found")
        end

        req.on "discard" do
          req.post { handle_buffer_panel_discard(req, session) }
          partial_error_response(404, "Partial not found")
        end

        partial_error_response(404, "Partial not found")
      end

      def handle_buffer_panel_apply(req, session)
        paths = extract_path_params(req.params)
        force = ["true", true].include?(req.params["force"])
        result = BufferService.new(session).apply(paths: paths, force: force)
        conflicts = Array(result[:conflicts])
        status, toast = classify_apply_outcome(result, conflicts)
        triggers = { "rubik:buffer-refresh" => {}, "rubik:refresh-buffer-recovery" => {} }
        triggers["rubik:toast"] = toast if toast
        write_hx_trigger(triggers)
        retry_paths = conflicts.map { |item| (item[:path] || item["path"]).to_s }
        render_buffer_panel(session, conflicts: conflicts, conflict_paths: retry_paths, status: status)
      rescue Session::DisposedError
        partial_error_response(410, "Session disposed")
      rescue Session::TurnInProgressError => e
        write_hx_trigger("rubik:toast" => toast_payload(e, "error"))
        render_buffer_panel(session, status: 409)
      rescue ArgumentError, Rubik::Error => e
        write_hx_trigger("rubik:toast" => toast_payload(e, "error"))
        render_buffer_panel(session, status: 422)
      end

      def classify_apply_outcome(result, conflicts)
        failed = Array(result[:failed])
        error_msg = result[:error].to_s
        if failed.any? || (conflicts.empty? && !error_msg.empty?)
          fallback = failed.length == 1 ? "Failed to save 1 file" : "Failed to save #{failed.length} files"
          msg = error_msg.empty? ? fallback : error_msg
          return [conflicts.empty? ? 422 : 409, toast_payload(msg, "error")]
        end
        return [409, nil] unless conflicts.empty?

        count = Array(result[:applied]).length
        [200, toast_payload(count == 1 ? "Saved 1 file" : "Saved #{count} files", "success")]
      end

      def handle_buffer_panel_discard(req, session)
        paths = extract_path_params(req.params)
        result = BufferService.new(session).discard(paths: paths)
        count = Array(result[:discarded]).length
        write_hx_trigger(
          "rubik:buffer-refresh" => {},
          "rubik:refresh-buffer-recovery" => {},
          "rubik:toast" => toast_payload(count == 1 ? "Discarded 1 change" : "Discarded #{count} changes", "warning")
        )
        render_buffer_panel(session)
      rescue Session::DisposedError
        partial_error_response(410, "Session disposed")
      rescue Session::TurnInProgressError => e
        write_hx_trigger("rubik:toast" => toast_payload(e, "error"))
        render_buffer_panel(session, status: 409)
      rescue ArgumentError, Rubik::Error => e
        write_hx_trigger("rubik:toast" => toast_payload(e, "error"))
        render_buffer_panel(session, status: 422)
      end

      def render_buffer_panel(session, conflicts: [], conflict_paths: [], status: 200)
        locals = PartialPresenters::Panels.buffer_panel_locals(session, conflicts: conflicts, conflict_paths: conflict_paths)
        existing = response["hx-trigger"] ? JSON.parse(response["hx-trigger"]) : {}
        existing["rubik:buffer-state"] = { dirty_files: locals[:dirty_files] }
        write_hx_trigger(existing)
        html_partial_response("buffer_panel", locals, status: status)
      end

      def extract_path_params(params)
        raw = params["paths"]
        raw = params["path"] if raw.nil?
        return nil if raw.nil?
        return raw.map(&:to_s).reject(&:empty?) if raw.is_a?(Array)

        str = raw.to_s
        str.empty? ? nil : [str]
      end
    end
  end
end
