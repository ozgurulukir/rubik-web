# frozen_string_literal: true

require_relative "test_helper"
require "tmpdir"
require "fileutils"

class TestFrontend < Minitest::Test
  include Rack::Test::Methods

  LOCAL_ASSETS = [
    "/vendor/htmx.min.js",
    "/vendor/hx-sse.min.js",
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
    assert_includes body, 'id="btn-toggle-status"'
    assert_includes body, 'id="btn-toggle-subagents"'
    assert_includes body, 'id="tab-changes"'
    assert_includes body, 'id="tab-subagents"'
    assert_includes body, 'id="tab-tasks"'
    assert_includes body, 'id="tab-diagnostics"'
    assert_includes body, 'id="changes-panel"'
    assert_includes body, 'id="subagents-panel"'
    assert_includes body, 'id="tasks-panel"'
    assert_includes body, 'id="diagnostics-panel"'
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
    assert_includes body, '<script type="module" src="/app.js', "Expected app.js to load as a native ES module (zero-build)"

    refute_match(%r{(?:src|href)\s*=\s*["']https?://}i, body, "Index HTML must not reference external CDN assets")
  end

  def test_all_vendored_and_app_assets_are_served_and_non_empty
    LOCAL_ASSETS.each do |asset_path|
      get asset_path, {}, { "HTTP_HOST" => "localhost:4567" }

      assert_equal 200, last_response.status, "Expected 200 for #{asset_path}"
      refute_empty last_response.body, "Expected non-empty body for #{asset_path}"
    end
  end

  # app.js/app.css are thin entry points; the real code lives in native
  # ES modules (public/js/) and @imported sheets (public/css/) so the
  # workspace stays zero-build (no bundler, no Node at runtime).
  def test_split_module_and_stylesheet_assets_are_served
    public_root = File.expand_path("../public", __dir__)
    js_files = Dir.glob(File.join(public_root, "js", "*.js"))
    css_files = Dir.glob(File.join(public_root, "css", "*.css"))

    refute_empty js_files, "Expected split ES modules under public/js/"
    refute_empty css_files, "Expected split stylesheets under public/css/"
    assert_includes js_files.map { |path| File.basename(path) }, "main.js"
    refute_includes js_files.map { |path| File.basename(path) }, "diagnostics.js"
    refute_includes js_files.map { |path| File.basename(path) }, "buffer_recovery.js"
    refute_includes js_files.map { |path| File.basename(path) }, "subagent-detail.js"
    refute_includes js_files.map { |path| File.basename(path) }, "api.js"
    assert_includes css_files.map { |path| File.basename(path) }, "tokens.css"
    assert_includes css_files.map { |path| File.basename(path) }, "status.css"

    (js_files + css_files).each do |path|
      asset_path = path.sub(public_root, "")
      get asset_path, {}, { "HTTP_HOST" => "localhost:4567" }

      assert_equal 200, last_response.status, "Expected 200 for #{asset_path}"
      refute_empty last_response.body, "Expected non-empty body for #{asset_path}"
    end
  end

  def test_module_imports_and_css_imports_resolve_to_real_files
    public_root = File.expand_path("../public", __dir__)

    Dir.glob(File.join(public_root, "js", "*.js")).each do |path|
      File.read(path).scan(/^\s*import\s+(?:[^"']*?\s+from\s+)?["'](\.[^"']+)["']/) do |(relative)|
        target = File.expand_path(relative, File.dirname(path))
        assert File.file?(target), "Expected #{path} import #{relative} to resolve to a real file (got #{target})"
      end
    end

    css_entry = File.read(File.join(public_root, "app.css"))
    css_entry.scan(/@import\s+["'](\.[^"']+)["']/) do |(relative)|
      target = File.expand_path(relative, public_root)
      assert File.file?(target), "Expected app.css @import #{relative} to resolve to a real file"
    end
  end
end
