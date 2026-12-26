# frozen_string_literal: true

require "erb"
require "rack/utils"

module Rubik
  module Web
    class ViewRenderer
      VIEWS_ROOT = File.expand_path("../../../views", __dir__)

      # Explicit template context so only safe, allowlisted values are exposed
      # to ERB templates (never API keys, tokens, or SecretStore objects).
      class TemplateContext
        attr_reader :session_id, :workspace_root, :active_model, :csrf_token, :version

        def initialize(session_id:, workspace_root:, active_model:, csrf_token:, version:)
          @session_id = session_id.to_s
          @workspace_root = workspace_root.to_s
          @active_model = active_model.to_s
          @csrf_token = csrf_token.to_s
          @version = version.to_s
        end

        def h(value)
          Rack::Utils.escape_html(value.to_s)
        end

        def template_binding
          binding
        end
      end

      def initialize(views_root: VIEWS_ROOT)
        @views_root = views_root
        @index_template = ERB.new(File.read(File.join(@views_root, "index.erb")), trim_mode: "-")
      end

      def render_index(session:, csrf_token:, version: VERSION)
        ctx = TemplateContext.new(
          session_id: session.id,
          workspace_root: session.root_dir,
          active_model: extract_model_name(session.config),
          csrf_token: csrf_token,
          version: version
        )
        @index_template.result(ctx.template_binding)
      end

      private

      def extract_model_name(config)
        return "default" if config.nil?

        model = if config.respond_to?(:default_model)
                  config.default_model
                elsif config.respond_to?(:model)
                  config.model
                end

        value = model.to_s.strip
        value.empty? ? "default" : value
      end
    end
  end
end
