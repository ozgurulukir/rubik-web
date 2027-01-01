# frozen_string_literal: true

require_relative "test_helper"
require "tmpdir"
require "fileutils"

class TestFrontendAccessibility < Minitest::Test
  include Rack::Test::Methods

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

  def test_accessibility_markup_and_focus_styles
    get "/", {}, { "HTTP_HOST" => "localhost:4567" }
    body = last_response.body

    assert_includes body, '<meta name="theme-color" content="#141312">'
    assert_match(/id="btn-toggle-subagents"[^>]*aria-controls="subagents-panel"/, body)
    assert_match(/id="btn-send"[^>]*aria-label="Send prompt"/, body)
    refute_match(/id="btn-send"[^>]*>\s*<span class="sr-only">/, body)

    css_root = File.expand_path("../public/css", __dir__)
    css = Dir.glob(File.join(css_root, "*.css")).to_h { |path| [File.basename(path), File.read(path)] }

    refute_match(/outline:\s*none/, css.values.join("\n"), "Stylesheets must not suppress focus outlines")
    assert_match(/\.palette-input:focus-visible/, css.fetch("palette.css"))
    assert_match(/\.composer textarea:focus-visible/, css.fetch("composer.css"))
    assert_match(/\.history-search:focus-visible/, css.fetch("sidebar.css"))
    assert_includes css.fetch("palette.css"), ".palette-item.is-active .palette-item-hint"

    coarse = css.fetch("accessibility.css")[/@media \(pointer: coarse\) \{(.*?)\n\}/m, 1]
    [".diff-file-jump", ".approval-option-check", ".palette-item", ".approval-input"].each do |selector|
      assert_includes coarse, selector, "Expected #{selector} touch target in coarse-pointer block"
    end

    assert_includes body, 'aria-describedby="composer-hint"'
  end

  # Guards the documented a11y patterns: per-kind toast lifetimes with
  # hover/focus pause, palette + model-menu wrap/Home/End navigation,
  # activedescendant option ids, sidebar focus return, announced
  # two-step confirmations, history result counts, theme bootstrap,
  # and Send-button focus handoff while busy.
  def test_accessibility_behaviors_are_wired_in_frontend_modules
    public_root = File.expand_path("../public", __dir__)
    read_js = ->(name) { File.read(File.join(public_root, "js", name)) }

    toast = read_js.call("toast.js")
    assert_includes toast, "error: 0"
    assert_includes toast, "warning: 8000"
    assert_includes toast, "info: 5000"
    assert_includes toast, '"mouseenter"'
    assert_includes toast, '"focusin"'
    assert_includes toast, "decoder.innerHTML = message;"
    assert_includes toast, "label.textContent = decodeHtmlEntities(String(message));"

    palette = read_js.call("palette.js")
    assert_includes palette, "(state.paletteIndex + 1) % count"
    assert_includes palette, '"Home"'
    assert_includes palette, '"End"'

    composer = read_js.call("composer.js")
    assert_includes composer, "aria-activedescendant"
    assert_includes composer, '"Home"'
    assert_includes composer, '"End"'
    model_menu_partial = File.read(File.expand_path("../views/partials/_model_menu.erb", __dir__))
    assert_includes model_menu_partial, "model-option-"
    assert_includes model_menu_partial, 'tabindex="-1"'
    assert_includes model_menu_partial, 'role="option"'

    sidebar = read_js.call("sidebar.js")
    assert_includes sidebar, "closeMobileSidebar({ restoreFocus: true })"

    sessions = read_js.call("sessions.js")
    assert_includes sessions, "CONFIRM_TIMEOUT_MS = 8000"
    assert_includes sessions, "announceConfirmation"
    refute_includes sessions, "Click again to delete"

    history_partial = File.read(File.expand_path("../views/partials/_history.erb", __dir__))
    assert_includes history_partial, 'id="history-results-live"'
    assert_includes history_partial, 'aria-live="polite"'
    assert_includes history_partial, 'hx-swap-oob="innerHTML"'

    theme = read_js.call("theme.js")
    assert_includes theme, "prefers-color-scheme: light"
    assert_includes theme, 'meta[name="theme-color"]'

    bootstrap = read_js.call("theme-bootstrap.js")
    assert_includes bootstrap, "prefers-color-scheme: light"
    assert_includes bootstrap, "rubik-web-theme"

    timeline = read_js.call("timeline.js")
    assert_includes timeline, "sendWasFocused"
    assert_includes timeline, "els.btnStop.focus()"

    erb = File.read(File.expand_path("../views/index.erb", __dir__))
    sidebar_erb = File.read(File.expand_path("../views/partials/_sidebar.erb", __dir__))
    stream_pane_erb = File.read(File.expand_path("../views/partials/_stream_pane.erb", __dir__))
    page_footer_erb = File.read(File.expand_path("../views/partials/_page_footer.erb", __dir__))
    assert_match(%r{/js/theme-bootstrap\.js\?v=<%= h\(asset_version\) %>}, erb)
    assert_includes stream_pane_erb, 'aria-describedby="composer-hint"'
    assert_includes sidebar_erb, 'id="history-results-live"'
    assert_includes page_footer_erb, 'id="confirm-live-region"'
    assert erb.index("theme-bootstrap.js") < erb.index("/app.css"),
           "Expected theme bootstrap to load before the main stylesheet (no FOUC)"
    favicon_line = erb.lines.find { |line| line.include?('rel="icon"') }
    refute_nil favicon_line
    assert_equal 5, favicon_line.scan("%3Crect ").length,
                 "Expected SVG favicon to keep its background tile and all 4 grid squares"
  end
end
