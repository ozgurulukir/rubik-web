# frozen_string_literal: true

require_relative "test_helper"
require "tmpdir"
require "fileutils"

class TestFrontend < Minitest::Test
  include Rack::Test::Methods

  LOCAL_ASSETS = [
    "/vendor/datastar.js",
    "/vendor/diff2html.min.js",
    "/vendor/diff2html.min.css",
    "/vendor/marked.min.js",
    "/vendor/highlight.min.js",
    "/vendor/github-dark.min.css",
    "/app.css",
    "/app.js"
  ].freeze

  def setup
    @tmpdir = Dir.mktmpdir("rubik-web-frontend-")
    @session_manager = Rubik::Web::SessionManager.new(default_root_dir: @tmpdir)
    @app_class = Rubik::Web::App.build(session_manager: @session_manager)
  end

  def teardown
    @session_manager.dispose_all!
    FileUtils.rm_rf(@tmpdir)
  end

  def app
    @app_class.app
  end

  def test_get_root_renders_three_pane_workspace_without_external_cdns
    get "/", {}, { "HTTP_HOST" => "localhost:4567" }

    assert_equal 200, last_response.status
    assert_includes last_response.content_type, "text/html"

    body = last_response.body
    session = @session_manager.default_session

    assert_match(/<meta name="csrf-token" content="[^"]+"/, body)
    assert_includes body, session.id
    assert_includes body, @tmpdir
    assert_includes body, 'id="sidebar"'
    assert_includes body, 'id="stream-pane"'
    assert_includes body, 'id="diff-pane"'
    assert_includes body, 'id="composer-form"'
    assert_includes body, 'id="diff-viewer"'
    assert_includes body, 'id="btn-theme-toggle"'
    assert_includes body, 'id="btn-new-session"'
    assert_includes body, 'id="btn-plan-mode"'
    assert_includes body, 'id="diff-files-strip"'
    assert_includes body, 'id="toast-container"'
    assert_includes body, 'id="command-palette"'
    assert_includes body, 'id="history-search"'
    assert_includes body, 'id="btn-toggle-subagents"'
    assert_includes body, 'id="tab-changes"'
    assert_includes body, 'id="tab-subagents"'
    assert_includes body, 'id="changes-panel"'
    assert_includes body, 'id="subagents-panel"'
    assert_includes body, 'id="subagent-tabs"'
    assert_includes body, 'id="subagent-detail"'
    assert_includes body, 'role="tablist"'
    refute_includes body, 'id="sidebar-subagents-group"'
    assert_includes body, 'id="empty-greeting"'
    assert_includes body, 'aria-live="polite"'
    assert_includes body, 'role="log"'
    assert_includes body, 'aria-pressed="true"'
    assert_includes body, "Enter to send"
    assert_includes body, "Esc"
    refute_includes body, "session-id-chip"

    LOCAL_ASSETS.each do |asset_path|
      assert_includes body, asset_path, "Expected index HTML to reference #{asset_path}"
    end
    assert_match(%r{/app\.css\?v=[0-9a-f]{12}}, body, "Expected cache-busting version on app.css")
    assert_match(%r{/app\.js\?v=[0-9a-f]{12}}, body, "Expected cache-busting version on app.js")

    refute_match(%r{(?:src|href)\s*=\s*["']https?://}i, body, "Index HTML must not reference external CDN assets")
  end

  def test_all_vendored_and_app_assets_are_served_and_non_empty
    LOCAL_ASSETS.each do |asset_path|
      get asset_path, {}, { "HTTP_HOST" => "localhost:4567" }

      assert_equal 200, last_response.status, "Expected 200 for #{asset_path}"
      refute_empty last_response.body, "Expected non-empty body for #{asset_path}"
    end
  end

  def test_get_root_never_exposes_api_keys_or_secrets
    secret_value = "sk-super-secret-live-key-987654321"
    fake_config = Struct.new(:default_model, :api_key, :secret_token, keyword_init: true).new(
      default_model: "gemini-2.5-pro",
      api_key: secret_value,
      secret_token: secret_value
    )
    fake_session = Struct.new(:id, :root_dir, :config, keyword_init: true).new(
      id: "sess_safe_1",
      root_dir: @tmpdir,
      config: fake_config
    )

    html = Rubik::Web::ViewRenderer.new.render_index(
      session: fake_session,
      csrf_token: "csrf-123"
    )

    assert_includes html, "gemini-2.5-pro"
    refute_includes html, secret_value
  end

  def test_view_renderer_formats_provider_and_name_from_model_spec_hash
    fake_config = Class.new do
      def model_spec(role)
        { provider: "anthropic", name: "claude-sonnet-4" } if role == :default
      end
    end.new
    fake_session = Struct.new(:id, :root_dir, :config, keyword_init: true).new(
      id: "sess_model_spec",
      root_dir: @tmpdir,
      config: fake_config
    )

    html = Rubik::Web::ViewRenderer.new.render_index(
      session: fake_session,
      csrf_token: "csrf-123"
    )

    assert_includes html, "anthropic/claude-sonnet-4"
  end

  def test_view_renderer_prefers_session_active_model_when_present
    fake_session = Struct.new(:id, :root_dir, :config, :active_model, keyword_init: true).new(
      id: "sess_active_model",
      root_dir: @tmpdir,
      config: nil,
      active_model: "openai/gpt-4.1"
    )

    html = Rubik::Web::ViewRenderer.new.render_index(
      session: fake_session,
      csrf_token: "csrf-123"
    )

    assert_includes html, "openai/gpt-4.1"
  end
end
