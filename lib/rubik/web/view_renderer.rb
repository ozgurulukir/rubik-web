# frozen_string_literal: true

require "digest"
require "erb"
require "rack/utils"

module Rubik
  module Web
    class ViewRenderer
      VIEWS_ROOT = File.expand_path("../../../views", __dir__)
      PUBLIC_ROOT = File.expand_path("../../../public", __dir__)

      # Explicit template context so only safe, allowlisted values are exposed
      # to ERB templates (never API keys, tokens, or SecretStore objects).
      class TemplateContext
        attr_reader :session_id, :workspace_root, :workspace_name, :active_model, :csrf_token, :asset_version

        def initialize(session_id:, workspace_root:, active_model:, csrf_token:, asset_version:)
          @session_id = session_id.to_s
          @workspace_root = workspace_root.to_s
          @workspace_name = File.basename(@workspace_root)
          @active_model = active_model.to_s
          @csrf_token = csrf_token.to_s
          @asset_version = asset_version.to_s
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

      def render_index(session:, csrf_token:)
        ctx = TemplateContext.new(
          session_id: session.id,
          workspace_root: session.root_dir,
          active_model: resolve_active_model(session),
          csrf_token: csrf_token,
          asset_version: asset_version
        )
        @index_template.result(ctx.template_binding)
      end

      private

      # Cache-busting token for static assets: any file change under public/
      # (mtime or size) changes the token, so browsers never run a stale
      # app.css/app.js against fresh HTML. Recomputed per render (cheap:
      # a handful of stat calls) so local development updates apply at once.
      def asset_version
        digest = Digest::SHA256.new
        Dir.glob(File.join(PUBLIC_ROOT, "**", "*"), sort: true).each do |path|
          next unless File.file?(path)

          stat = File.stat(path)
          digest.update("#{path}:#{stat.mtime.to_i}:#{stat.size}\n")
        end
        digest.hexdigest[0, 12]
      rescue SystemCallError
        "dev"
      end

      def resolve_active_model(session)
        if session.respond_to?(:active_model)
          explicit = session.active_model.to_s.strip
          return explicit unless explicit.empty?
        end

        extract_model_name(session.config)
      end

      def extract_model_name(config)
        return "default" if config.nil?

        model = model_from_spec(config) || model_from_accessor(config)
        value = model.to_s.strip
        value.empty? ? "default" : value
      end

      def model_from_spec(config)
        return nil unless config.respond_to?(:model_spec)

        spec = config.model_spec(:default)
        return nil unless spec.is_a?(Hash)

        name = (spec["name"] || spec[:name]).to_s.strip
        return nil if name.empty?

        provider = (spec["provider"] || spec[:provider]).to_s.strip
        provider.empty? ? name : "#{provider}/#{name}"
      end

      def model_from_accessor(config)
        if config.respond_to?(:default_model)
          config.default_model
        elsif config.respond_to?(:model)
          config.model
        end
      end
    end
  end
end
