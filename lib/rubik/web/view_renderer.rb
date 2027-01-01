# frozen_string_literal: true

require "digest"
require "erb"
require "rack/utils"

module Rubik
  module Web
    class ViewRenderer
      VIEWS_ROOT = File.expand_path("../../../views", __dir__)
      PUBLIC_ROOT = File.expand_path("../../../public", __dir__)
      PARTIAL_NAME_REGEX = /\A[a-z][a-z0-9_]*\z/
      LOCAL_NAME_REGEX = /\A[a-z_][a-zA-Z0-9_]*\z/

      class UnknownPartialError < StandardError; end

      # Explicit context for HTML partial fragments with strict HTML escaping.
      class PartialContext
        RESERVED_LOCAL_NAMES = [:h, :partial].freeze

        def initialize(locals = {}, partial_renderer: nil)
          @locals = locals.transform_keys(&:to_sym).freeze
          @partial_renderer = partial_renderer
        end

        def h(value)
          Rack::Utils.escape_html(value.to_s)
        end

        # Render a nested partial (e.g. transcript embedding _tool_card)
        # instead of duplicating its markup inline in the parent template.
        def partial(name, locals = {})
          raise "Nested partial rendering is unavailable" unless @partial_renderer

          @partial_renderer.render_partial(name, locals)
        end

        def template_binding
          ctx_binding = empty_binding
          @locals.each do |key, value|
            raise ArgumentError, "Invalid partial local name: #{key}" unless LOCAL_NAME_REGEX.match?(key.to_s)
            raise ArgumentError, "Reserved partial local name: #{key}" if RESERVED_LOCAL_NAMES.include?(key)

            ctx_binding.local_variable_set(key, value)
          end
          ctx_binding
        end

        private

        # Isolate template locals from template_binding loop variables.
        def empty_binding
          binding
        end
      end

      # Explicit template context so only safe, allowlisted values are exposed
      # to ERB templates (never API keys, tokens, or SecretStore objects).
      class TemplateContext
        attr_reader :session_id, :workspace_id, :workspace_root, :workspace_name, :active_model, :csrf_token,
                    :asset_version, :buffer_recovery_html, :goal_mode_title, :goal_mode_staged_only

        def initialize(session_id:, workspace_root:, active_model:, csrf_token:, asset_version:,
                       workspace_id: nil, buffer_recovery_html: "",
                       goal_mode_title: PartialPresenters::GOAL_MODE_MANUAL_TITLE, goal_mode_staged_only: true,
                       partial_renderer: nil)
          @session_id = session_id.to_s
          @workspace_root = workspace_root.to_s
          @workspace_id = (workspace_id || SessionManager.workspace_id_for(@workspace_root)).to_s
          @workspace_name = File.basename(@workspace_root)
          @active_model = active_model.to_s
          @csrf_token = csrf_token.to_s
          @asset_version = asset_version.to_s
          @buffer_recovery_html = buffer_recovery_html.to_s
          @goal_mode_title = goal_mode_title.to_s
          @goal_mode_staged_only = goal_mode_staged_only == true
          @partial_renderer = partial_renderer
        end

        def h(value)
          Rack::Utils.escape_html(value.to_s)
        end

        # Render a nested partial from the index template (e.g. sidebar, stream pane).
        def partial(name, locals = {})
          raise "Nested partial rendering is unavailable" unless @partial_renderer

          @partial_renderer.render_partial(name, locals)
        end

        def template_binding
          binding
        end
      end

      def initialize(views_root: VIEWS_ROOT)
        @views_root = views_root
        @partials_root = File.join(@views_root, "partials")
        @index_template = ERB.new(File.read(File.join(@views_root, "index.erb")), trim_mode: "-")
      end

      def render_index(session:, csrf_token:)
        recovery_locals = PartialPresenters.buffer_recovery_locals(session, tolerate_invalid_snapshots: true)
        buffer_recovery_html = render_partial("buffer_recovery", recovery_locals)
        goal_mode_title = recovery_locals[:goal_mode_title]
        ctx = TemplateContext.new(
          session_id: session.id,
          workspace_id: SessionManager.workspace_id_for(session.root_dir),
          workspace_root: session.root_dir,
          active_model: resolve_active_model(session),
          csrf_token: csrf_token,
          asset_version: asset_version,
          buffer_recovery_html: buffer_recovery_html,
          goal_mode_title: goal_mode_title,
          goal_mode_staged_only: recovery_locals[:model_can_apply] != true,
          partial_renderer: self
        )
        @index_template.result(ctx.template_binding)
      end

      def render_partial(name, locals = {})
        path = resolve_partial_path(name)
        template = ERB.new(File.read(path), trim_mode: "-")
        ctx = PartialContext.new(locals, partial_renderer: self)
        template.result(ctx.template_binding)
      end

      def resolve_active_model(session)
        if session.respond_to?(:active_model)
          explicit = session.active_model.to_s.strip
          return explicit unless explicit.empty?
        end

        extract_model_name(session.config)
      end

      private

      def resolve_partial_path(name)
        partial_name = name.to_s
        raise UnknownPartialError, "Unknown partial" unless PARTIAL_NAME_REGEX.match?(partial_name)

        base_dir = File.realpath(@partials_root)
        candidate = File.realpath(File.join(base_dir, "_#{partial_name}.erb"))
        raise UnknownPartialError, "Unknown partial" unless candidate.start_with?("#{base_dir}#{File::SEPARATOR}") && File.file?(candidate)

        candidate
      rescue Errno::ENOENT, Errno::ENOTDIR
        raise UnknownPartialError, "Unknown partial"
      end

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
