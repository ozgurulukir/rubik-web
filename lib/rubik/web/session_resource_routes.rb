# frozen_string_literal: true

require "digest"

module Rubik
  module Web
    # Approval, virtual-buffer, and HTML-partial sub-routes for /sessions/:id/*.
    module SessionResourceRoutes
      private

      def route_session_partials(req, session)
        req.is String do |partial_name|
          req.get do
            return error_response(410, "Session disposed") if session.disposed?

            html = render_session_partial(partial_name, session)
            return error_response(404, "Partial not found") unless html

            response["content-type"] = "text/html; charset=utf-8"
            response["cache-control"] = "no-store"
            html
          end
        end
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

      def route_session_approvals(req, session)
        req.is do
          req.get { { session_id: session.id, approvals: session.approval_broker.pending } }
        end

        req.on String do |approval_id|
          req.post do
            with_session_errors do
              result = session.approval_broker.resolve(
                approval_id,
                decision: req.params["decision"],
                answer: req.params["answer"]
              )
              { session_id: session.id, approval: result }
            end
          end
        end
      end

      def route_session_buffer(req, session)
        buffer_service = BufferService.new(session)

        req.is do
          req.get { render_buffer_snapshot(req, buffer_service) }
        end

        req.on "apply" do
          req.post do
            with_session_errors(argument_error_status: 422) do
              result = buffer_service.apply(paths: req.params["paths"], force: req.params["force"] == true)
              response.status = result[:conflicts].empty? ? 200 : 409
              result
            end
          end
        end

        req.on "discard" do
          req.post do
            with_session_errors(argument_error_status: 422) do
              buffer_service.discard(paths: req.params["paths"])
            end
          end
        end

        req.on "snapshots" do
          req.get { with_session_errors(argument_error_status: 422) { buffer_service.snapshots } }
        end

        req.on "undo" do
          req.post do
            with_session_errors(argument_error_status: 422) { buffer_service.undo }
          end
        end

        req.on "rollback" do
          req.post do
            with_session_errors(argument_error_status: 422) do
              result = buffer_service.rollback(req.params["snapshot_id"])
              response.status = 404 unless result[:restored]
              result
            end
          end
        end

        req.on "auto_apply" do
          req.get do
            {
              session_id: session.id,
              mode: session.auto_apply_mode,
              allowed_modes: Session::AUTO_APPLY_MODES
            }
          end

          req.post do
            with_session_errors(argument_error_status: 422) do
              { session_id: session.id, mode: session.set_auto_apply_mode!(req.params["mode"]) }
            end
          end
        end
      end

      def render_buffer_snapshot(req, buffer_service)
        snapshot = buffer_service.snapshot
        etag = buffer_etag(snapshot)
        response["ETag"] = etag
        if if_none_match_matches?(req.env["HTTP_IF_NONE_MATCH"], etag)
          response.status = 304
          ""
        else
          snapshot
        end
      end

      # RFC 9110 weak comparison for GET/HEAD: opaque-tags must match,
      # regardless of W/ prefixes; accepts lists and "*".
      def if_none_match_matches?(header, etag)
        return false if header.nil?

        opaque = opaque_etag(etag)
        header.to_s.scan(%r{\*|W/"[^"]*"|"[^"]*"}).any? do |candidate|
          candidate == "*" || opaque_etag(candidate) == opaque
        end
      end

      def opaque_etag(tag)
        tag.to_s.sub(%r{\AW/}, "").delete_prefix('"').delete_suffix('"')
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
