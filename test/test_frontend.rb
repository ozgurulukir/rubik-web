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
    assert_includes history_partial, 'hx-swap-oob="true"'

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
    assert_match(%r{/js/theme-bootstrap\.js\?v=<%= h\(asset_version\) %>}, erb)
    assert_includes erb, 'aria-describedby="composer-hint"'
    assert_includes erb, 'id="history-results-live"'
    assert_includes erb, 'id="confirm-live-region"'
    assert erb.index("theme-bootstrap.js") < erb.index("/app.css"),
           "Expected theme bootstrap to load before the main stylesheet (no FOUC)"
    favicon_line = erb.lines.find { |line| line.include?('rel="icon"') }
    refute_nil favicon_line
    assert_equal 5, favicon_line.scan("%3Crect ").length,
                 "Expected SVG favicon to keep its background tile and all 4 grid squares"
  end

  def test_htmx4_runtime_and_lifecycle_hooks_are_wired_under_strict_csp
    get "/", {}, { "HTTP_HOST" => "localhost:4567" }

    assert_equal 200, last_response.status
    body = last_response.body
    csp = last_response.headers["content-security-policy"]

    assert_includes csp, "default-src 'self'"
    assert_includes csp, "script-src 'self'"
    assert_includes csp, "style-src 'self'"
    assert_includes csp, "form-action 'self'"
    assert_includes csp, "worker-src 'self'"
    refute_includes csp, "unsafe-eval"
    refute_includes csp, "unsafe-inline"

    assert_includes body, '<meta name="htmx-config" content="includeIndicatorCSS:false">'
    assert_match(%r{<script src="/vendor/htmx\.min\.js\?v=[0-9a-f]{12}"></script>}, body)
    assert_match(%r{<script src="/vendor/hx-sse\.min\.js\?v=[0-9a-f]{12}"></script>}, body)
    refute_includes body, "hx-ext="
    assert body.index("/vendor/htmx.min.js") < body.index("/vendor/hx-sse.min.js"),
           "Expected htmx.min.js to load before hx-sse.min.js"
    assert body.index("/vendor/hx-sse.min.js") < body.index("/app.js"),
           "Expected hx-sse.min.js to load before app.js"

    public_root = File.expand_path("../public", __dir__)
    context_js = File.read(File.join(public_root, "js", "context.js"))
    assert_includes context_js, "export function getActiveSessionId()"
    assert_includes context_js, "export function getActiveWorkspaceId()"
    refute_includes context_js, "export const sessionId"

    Dir.glob(File.join(public_root, "js", "*.js")).each do |path|
      refute_match(/\bconst sessionId\b|import\s*\{[^}]*\bsessionId\b/, File.read(path),
                   "Expected #{File.basename(path)} to use getActiveSessionId() instead of frozen sessionId")
    end

    main_js = File.read(File.join(public_root, "js", "main.js"))
    assert_includes main_js, 'from "./htmx_lifecycle.js"'
    assert_includes main_js, "export { registerSwapHandler } from \"./htmx_lifecycle.js\";"
    assert_includes main_js, "bindHtmxLifecycle();"

    htmx_lifecycle_js = File.read(File.join(public_root, "js", "htmx_lifecycle.js"))
    assert_includes htmx_lifecycle_js, '"htmx:config:request"'
    assert_includes htmx_lifecycle_js, 'headers["X-CSRF-Token"] = token'
    assert_includes htmx_lifecycle_js, "ev.detail.ctx.request.headers"
    assert_includes htmx_lifecycle_js, "window.location.origin"
    assert_includes htmx_lifecycle_js, '"htmx:before:swap"'
    assert_includes htmx_lifecycle_js, '"htmx:after:swap"'
    assert_includes htmx_lifecycle_js, '"htmx:before:cleanup"'
    assert_includes htmx_lifecycle_js, "export function registerSwapHandler("

    versions_md = File.read(File.join(public_root, "vendor", "VERSIONS.md"))
    assert_includes versions_md, "htmx.min.js"
    assert_includes versions_md, "hx-sse.min.js"
    assert_includes versions_md, "4.0.2"
    assert_includes versions_md, "hx-csp.min.js"
  end

  def test_phase3_partials_use_csp_safe_htmx4_attributes_with_single_hx_sse_stream
    views_root = File.expand_path("../views", __dir__)
    templates = [File.join(views_root, "index.erb")] + Dir.glob(File.join(views_root, "partials", "*.erb"))
    sse_connect_count = 0

    templates.each do |path|
      content = File.read(path)
      name = File.basename(path)
      refute_match(/\bhx-on:/i, content, "#{name} must not use hx-on:* under strict CSP")
      refute_match(/\bhx-(?:vals|confirm)\s*=\s*["']\s*js:/i, content, "#{name} must not use js: expressions")
      refute_match(/\sstyle\s*=/i, content, "#{name} must not use inline style attributes")
      refute_match(/\bhx-disabled-elt\b/i, content, "#{name} must use htmx 4 hx-disable instead of hx-disabled-elt")
      refute_match(/\bqueue:last\b/i, content, "#{name} must use space-separated queue last in htmx 4")
      refute_match(/<form\b[^>]*\bhx-disable="this"/i, content, "#{name} must not use hx-disable='this' on <form>")
      refute_match(/<script(?![^>]*\bsrc=)[^>]*>/i, content, "#{name} must not contain inline script tags")
      sse_connect_count += content.scan(/\bhx-sse:connect=/).length
    end

    assert_equal 1, sse_connect_count, "Expected exactly one hx-sse:connect container per page"

    public_root = File.expand_path("../public", __dir__)
    Dir.glob(File.join(public_root, "js", "*.js")).each do |path|
      refute_match(/\bnew EventSource\b/, File.read(path),
                   "#{File.basename(path)} must not open a second EventSource alongside hx-sse:connect")
    end

    index_erb = File.read(File.join(views_root, "index.erb"))
    assert_includes index_erb, 'data-workspace-id="<%= h(workspace_id) %>"'
    assert_includes index_erb, 'data-session-id="<%= h(session_id) %>"'
    assert_includes index_erb, 'id="sse-bridge"'
    assert_includes index_erb, 'hx-sse:connect="/sessions/<%= h(session_id) %>/events"'
    assert_includes index_erb, 'hx-post="/sessions/<%= h(session_id) %>/partials/turns"'
    assert_includes index_erb, 'hx-disable="find button[type=submit]"'
    assert_includes index_erb, 'hx-get="/sessions/<%= h(session_id) %>/partials/models"'
    assert_includes index_erb, 'hx-post="/sessions/<%= h(session_id) %>/partials/cancel"'
    assert_includes index_erb, 'id="buffer-recovery"'
    assert_includes index_erb, 'hx-trigger="rubik:refresh-buffer-recovery from:document, buffer_updated from:document"'
    assert_includes index_erb, 'hx-trigger="load, every 3s, rubik:refresh-status from:document"'
    assert_includes index_erb, 'hx-sync="this:replace"'
    buffer_recovery_tag = index_erb[/<div id="buffer-recovery".*?hx-trigger="[^"]+">/m]
    refute_nil buffer_recovery_tag
    assert_includes buffer_recovery_tag, 'hx-sync="this:queue last"'
    refute_includes buffer_recovery_tag, 'hx-sync="this:replace"'

    palette_js = File.read(File.expand_path("../public/js/palette.js", __dir__))
    assert_includes palette_js, 'document.querySelector("#btn-buffer-undo")'
    assert_includes palette_js, "source: btn"
    assert_includes palette_js, "btn.disabled"

    htmx_lifecycle_js = File.read(File.expand_path("../public/js/htmx_lifecycle.js", __dir__))
    assert_includes htmx_lifecycle_js, '"htmx:before:request"'
    assert_includes htmx_lifecycle_js, '"rubik:toast"'
    assert_includes htmx_lifecycle_js, '"rubik:buffer-refresh"'
    assert_includes htmx_lifecycle_js, '"rubik:buffer-state"'
    assert_includes htmx_lifecycle_js, '"rubik:tasks-updated"'
    assert_includes htmx_lifecycle_js, '"rubik:subagents-updated"'
    assert_includes htmx_lifecycle_js, '"visibilitychange"'
    assert_includes htmx_lifecycle_js, "text/html"
    assert_includes htmx_lifecycle_js, "Security token expired. Reload the page and try again."
    assert_includes htmx_lifecycle_js, "Session is no longer available."
    assert_includes htmx_lifecycle_js, 'method !== "GET" && (status === 403 || status >= 500)'
    assert_includes htmx_lifecycle_js, 'sourceEventType === "load" || sourceEventType === "rubik:refresh-status"'
    assert_includes htmx_lifecycle_js, "enhanceMarkdownBlocks"

    main_js = File.read(File.expand_path("../public/js/main.js", __dir__))
    assert_includes main_js, "bindEvents();"
    assert_includes main_js, "resetWorkspaceState"
    assert_includes main_js, "resetComposerState();"
    assert_includes main_js, "resetEventBridgeState();"
    assert_includes main_js, "resetSubagentUiState();"
    refute_includes main_js, "refreshModels();"
    assert_includes main_js, "refreshEls"

    composer_js = File.read(File.expand_path("../public/js/composer.js", __dir__))
    assert_includes composer_js, '"htmx:error"'
    assert_includes composer_js, 'rollbackPendingSubmit("Network error — server unreachable.")'
    assert_includes composer_js, 'triggerHeader.includes("rubik:turn-rejected")'
    assert_includes composer_js, '"htmx:finally:request"'
    assert_includes composer_js, "if (state.busy) updateSendState();"
    assert_includes composer_js, "export function resetComposerState()"
    assert_includes composer_js, '!(target instanceof Element) || target.id !== "model-menu"'

    quality_js = File.read(File.expand_path("../public/js/quality_actions.js", __dir__))
    assert_includes quality_js, 'import { showToast } from "./toast.js";'
    assert_includes quality_js, "const FAILURE_DEDUP_MS = 2000;"
    assert_includes quality_js, "function formatExitCode(data)"
    assert_includes quality_js, "export function resetQualityFailureDedup()"
    assert_includes quality_js, "statusEl.textContent = data.ok ? `${label} passed` : `${label} failed (exit ${formatExitCode(data)})`;"
    assert_includes quality_js, "notifyQualityFailure(data);"
    assert_includes quality_js, "notifyQualityFailure(ev && ev.detail);"
    assert_includes quality_js, "Running ${formatQualityLabel(action)}…"
    assert_includes quality_js, "Object.prototype.hasOwnProperty.call(ACTION_LABELS, action)"
    refute_includes quality_js, "wasRunning"
    assert_includes main_js, "resetQualityFailureDedup();"

    buffer_js = File.read(File.expand_path("../public/js/buffer.js", __dir__))
    assert_includes buffer_js, "export function resetDiscardAllConfirm()"
    assert_includes buffer_js, "resetDiscardAllConfirm();"
    assert_includes main_js, "resetDiscardAllConfirm();"

    assert_includes htmx_lifecycle_js, "#tasks-list intentionally keeps polling while the drawer is closed"
    assert_includes htmx_lifecycle_js, "if (isEveryPoll && document.hidden)"
    assert_includes htmx_lifecycle_js, "if (subagentsTabOpen)"
    refute_includes htmx_lifecycle_js, "if (state.busy || subagentsTabOpen)"
    assert_match(/sourceId === "subagent-detail" && isEveryPoll && !subagentsTabOpen/, htmx_lifecycle_js)

    sse_bridge_tag = index_erb[%r{<div id="sse-bridge".*?</div>}m]
    refute_nil sse_bridge_tag
    assert_includes sse_bridge_tag, 'hx-config="sse.pauseOnBackground:false"'

    subagent_detail_tag = index_erb[/<div id="subagent-detail".*?hx-trigger="[^"]+">/m]
    refute_nil subagent_detail_tag
    assert_includes subagent_detail_tag, "subagent_started from:document"
    assert_includes subagent_detail_tag, "subagent_state_changed from:document"

    events_js = File.read(File.expand_path("../public/js/events.js", __dir__))
    assert_includes events_js, "export function resetEventBridgeState()"
    assert_includes events_js, "resetQualityFailureDedup();"
    assert_includes events_js, '"subagent_started", "subagent_state_changed"'
    assert_includes events_js, "const SUBAGENT_TOOLS = new Set(["
    ["invoke_subagent", "manage_subagents", "send_message"].each do |tool_name|
      assert_includes events_js, "\"#{tool_name}\""
    end
    refute_match(/eventName === "tool_call"[^}]*refreshSubagents/, events_js)
    assert_match(/eventName === "tool_result"[\s\S]*?isSubagentTool\(data\)[\s\S]*?refreshSubagents\(\)/, events_js)

    subagents_js = File.read(File.expand_path("../public/js/subagents.js", __dir__))
    assert_includes subagents_js, "export function resetSubagentUiState()"
    assert_includes subagents_js, 'subagent_started: "started"'
    assert_includes subagents_js, 'subagent_state_changed: "updated"'
    assert_includes subagents_js, 'eventName === "subagent_state_changed"'
    assert_includes subagents_js, 'eventName === "subagent_started"'

    tools_js = File.read(File.expand_path("../public/js/tools.js", __dir__))
    assert_includes tools_js, "await window.htmx.swap("
    assert_includes tools_js, 'morphed.dataset.hydrated = "true"'
    assert_includes tools_js, "await swapToolCardHtml(entry, html);"

    tool_card_erb = File.read(File.expand_path("../views/partials/_tool_card.erb", __dir__))
    assert_includes tool_card_erb, 'data-hydrated="true"'

    assert_includes index_erb, 'hx-trigger="input changed delay:200ms, search"'
    assert_includes index_erb, 'id="btn-new-session"'
    assert_includes index_erb, 'hx-post="/sessions/<%= h(session_id) %>/partials/sessions/new"'
    assert_includes index_erb, 'hx-get="/sessions/<%= h(session_id) %>/partials/subagents"'
    assert_includes index_erb, 'hx-post="/sessions/<%= h(session_id) %>/partials/quality_actions"'
    assert_includes index_erb, 'hx-get="/sessions/<%= h(session_id) %>/partials/goal"'
    assert_includes index_erb, 'hx-get="/sessions/<%= h(session_id) %>/partials/buffer"'

    pane_js = File.read(File.expand_path("../public/js/pane.js", __dir__))
    refute_includes pane_js, "subagentPollTimer"
    refute_includes pane_js, "setInterval"
  end

  def test_diff_viewer_contains_line_numbers_and_scrolls_internally
    diff_css = File.read(File.expand_path("../public/css/diff.css", __dir__))
    relative_rules = diff_css.scan(/([^{}]*)\{[^}]*position:\s*relative;[^}]*\}/m).flatten.join("\n")
    assert_includes relative_rules, ".diff-viewer .d2h-file-diff",
                    "Expected .d2h-file-diff to establish a positioning context"
    assert_includes relative_rules, ".diff-viewer .d2h-file-side-diff",
                    "Expected .d2h-file-side-diff to establish a positioning context"

    buffer_js = File.read(File.expand_path("../public/js/buffer.js", __dir__))
    assert_includes buffer_js, "viewer.getClientRects().length === 0"
    assert_includes buffer_js, "viewer.clientTop"
    assert_includes buffer_js, "viewer.scrollTo("
    assert_includes buffer_js, 'openPaneTab("changes")'
    assert_includes buffer_js, "closeMobileSidebar();"
    refute_includes buffer_js, "scrollIntoView("
  end

  def test_focus_and_scroll_helpers_avoid_ancestor_scrolling
    public_root = File.expand_path("../public/js", __dir__)

    composer_js = File.read(File.join(public_root, "composer.js"))
    refute_includes composer_js, "scrollIntoView("
    assert_includes composer_js, "menu.getClientRects().length === 0"
    assert_includes composer_js, "menu.scrollTop"

    palette_js = File.read(File.join(public_root, "palette.js"))
    assert_includes palette_js, "els.historySearch.focus({ preventScroll: true })"
    assert_includes palette_js, "scroller.scrollTop = 0"

    sidebar_js = File.read(File.join(public_root, "sidebar.js"))
    assert_includes sidebar_js, "els.btnNewSession.focus({ preventScroll: true })"
  end

  def test_diff_file_lookup_handles_renames_and_exact_priority
    buffer_js = File.read(File.expand_path("../public/js/buffer.js", __dir__))
    assert_includes buffer_js, 'const RENAME_ARROW = " → ";'
    assert_includes buffer_js, "function findEnclosingBracePair("
    assert_includes buffer_js, "function expandRenameHeader("

    fn_body = buffer_js[/export function findDiffFileIndex\([^)]*\)\s*\{(.*?)\n\}/m, 1]
    refute_nil fn_body, "Expected findDiffFileIndex function body in buffer.js"
    assert_includes fn_body, "if (!relPath) return -1;"

    exact_pos = fn_body.index("t === relPath")
    rename_pos = fn_body.index("expandRenameHeader(t).includes(relPath)")
    suffix_pos = fn_body.index("t.endsWith(`/${relPath}`)")
    rename_suffix_pos = fn_body.index("expandRenameHeader(t).some(")
    substr_pos = fn_body.index("t.includes(relPath)")
    [exact_pos, rename_pos, suffix_pos, rename_suffix_pos, substr_pos].each { |pos| refute_nil pos }
    assert exact_pos < rename_pos && rename_pos < suffix_pos &&
           suffix_pos < rename_suffix_pos && rename_suffix_pos < substr_pos,
           "Expected findDiffFileIndex priority: exact < rename < suffix < rename-suffix < substring"
  end

  # Issue #51: a target=_blank preserved by the inline-HTML sanitizer must
  # always carry rel="noopener noreferrer" (tabnabbing defense-in-depth),
  # matching the outer link renderer. Scoped to sanitizeInlineHtml so the
  # renderer's pre-existing forced rel cannot satisfy this accidentally.
  def test_markdown_sanitizer_forces_noopener_noreferrer_for_blank_targets
    markdown_js = File.read(File.expand_path("../public/js/markdown.js", __dir__))

    sanitizer = markdown_js[/^function sanitizeInlineHtml\(html\) \{.*?^\}/m]
    refute_nil sanitizer, "Expected sanitizeInlineHtml in markdown.js"

    assert_match(/attrName === "target" && value\.trim\(\)\.toLowerCase\(\) === "_blank"/, sanitizer)
    # Anchor-scoped: target is only meaningful on <a>, and the forced rel
    # replaces any author-supplied rel so it cannot weaken the guard.
    assert_includes sanitizer, 'if (safe && name === "a" && opensBlank)'
    assert_includes sanitizer, "safeAttrs.splice(i, 1)"
    assert_includes sanitizer, 'rel="noopener noreferrer"'

    # Existing sanitizer guards stay intact: the URL scheme check and the
    # allowed tag/attr sets are unchanged by the rel forcing.
    assert_includes sanitizer, "!sanitizeUrl(value)"
    assert_includes markdown_js, 'const LABEL_ALLOWED_TAGS = new Set(["strong", "em", "del", "code", "br", "a", "img"]);'
    assert_includes markdown_js, 'const LABEL_ALLOWED_ATTRS = new Set(["href", "src", "rel", "target", "alt", "loading"]);'

    # The outer link renderer already forces the same rel on its own
    # target=_blank anchors; keep that behavior pinned too.
    assert_includes markdown_js, '<a href="${escapeHtml(href)}" rel="noopener noreferrer" target="_blank">${label}</a>'
  end

  # Issue #53: dead-state hygiene bundle — resolveApprovalCard must drop the
  # approvalCards entry, pagehide must disconnect like beforeunload, the
  # palette must focus its input exactly once per open, and the transcript
  # must render tool cards through the shared _tool_card partial.
  def test_dead_state_hygiene_for_approvals_events_and_palette
    public_root = File.expand_path("../public/js", __dir__)

    approvals_js = File.read(File.join(public_root, "approvals.js"))
    resolver = approvals_js[/export function resolveApprovalCard\(data\) \{.*?\n\}/m]
    refute_nil resolver, "Expected resolveApprovalCard in approvals.js"
    assert_includes resolver, "state.approvalCards.delete(id)"

    main_js = File.read(File.join(public_root, "main.js"))
    assert_includes main_js, 'window.addEventListener("beforeunload", disconnectEvents)'
    assert_includes main_js, 'window.addEventListener("pagehide", disconnectEvents)'

    palette_js = File.read(File.join(public_root, "palette.js"))
    opener = palette_js[/export function openPalette\(\) \{.*?\n\}/m]
    refute_nil opener, "Expected openPalette in palette.js"
    assert_equal 1, opener.scan("focusPaletteInput()").length,
                 "Expected openPalette to focus the palette input exactly once"
    refute_includes opener, "els.paletteInput.focus()"
    assert_equal 1, palette_js.scan("els.paletteInput.focus()").length,
                 "Expected a single paletteInput.focus() call site (the guarded helper)"
    assert_includes palette_js, "if (document.activeElement === els.paletteInput) return;"

    context_js = File.read(File.join(public_root, "context.js"))
    refute_includes context_js, "eventSource"
    refute_includes context_js, "subagentsAbort"
    refute_includes context_js, "subagentsRequestSeq"

    Dir.glob(File.join(public_root, "*.js")).each do |path|
      source = File.read(path)
      refute_includes source, "state.eventSource", "#{File.basename(path)} must not reference dead state.eventSource"
      refute_includes source, "state.subagentsAbort", "#{File.basename(path)} must not reference dead state.subagentsAbort"
    end
  end

  # Issue #53: _transcript.erb must not duplicate _tool_card markup inline;
  # it delegates to the shared partial, and transcript output is unchanged
  # (no data-hydrated on transcript cards, escaped paired output present).
  def test_transcript_renders_tool_cards_via_shared_partial_unchanged
    views_root = File.expand_path("../views", __dir__)
    transcript_erb = File.read(File.join(views_root, "partials", "_transcript.erb"))
    refute_includes transcript_erb, "tool-card-inner"
    refute_includes transcript_erb, 'id="tool-card-'
    assert_includes transcript_erb, 'partial("tool_card", item[:locals])'

    renderer = Rubik::Web::ViewRenderer.new
    session = Struct.new(:id, :root_dir).new("sess_hygiene_53", "/tmp/rubik-web-hygiene-53")
    messages = [
      { "role" => "user", "content" => "Inspect <b>app.rb</b> please" },
      { "role" => "tool_call", "tool" => "read_file", "call_id" => "c53", "args" => { "path" => "app.rb" } },
      { "role" => "tool_result", "tool" => "read_file", "call_id" => "c53", "status" => "ok",
        "output" => "puts :hi <script>x()</script>" }
    ]
    locals = Rubik::Web::PartialPresenters::Timeline.transcript_locals(session, messages)
    # Route adds preview flags (see SessionPartialTimelineRoutes).
    locals[:is_preview] = false
    locals[:preview_session_id] = session.id
    html = renderer.render_partial("transcript", locals)

    assert_equal 1, html.scan('class="tool-card"').length
    refute_includes html, "data-hydrated"
    assert_includes html, "puts :hi"
    refute_includes html, "<script>"
    assert_includes html, "&lt;script&gt;"
    assert_includes html, "is-done"

    # The standalone tool_card partial keeps its hydrated marker for the
    # JS morph path (tools.js checks dataset.hydrated).
    standalone_locals = Rubik::Web::PartialPresenters::Timeline.tool_card_locals(messages[2], is_result: true)
    standalone = renderer.render_partial("tool_card", standalone_locals)
    assert_includes standalone, 'data-hydrated="true"'
    assert_includes standalone, "puts :hi <script>x()</script>".gsub("<script>", "&lt;script&gt;").gsub("</script>", "&lt;/script&gt;")
  end

  # CodeQL js/superfluous-trailing-arguments: the zero-parameter goal handlers
  # must be called without the unused `data` argument.
  def test_goal_event_handlers_are_called_without_superfluous_arguments
    events_js = File.read(File.expand_path("../public/js/events.js", __dir__))
    goal_js = File.read(File.expand_path("../public/js/goal.js", __dir__))

    assert_includes goal_js, "export function handleGoalStarted() {"
    assert_includes goal_js, "export function handleGoalProgress() {"
    assert_includes events_js, 'if (eventName === "goal_started") handleGoalStarted();'
    assert_includes events_js, 'else if (eventName === "goal_progress") handleGoalProgress();'
    refute_includes events_js, "handleGoalStarted(data)"
    refute_includes events_js, "handleGoalProgress(data)"
  end

  def test_goal_mode_availability_syncs_on_buffer_recovery_swap
    goal_js = File.read(File.expand_path("../public/js/goal.js", __dir__))
    main_js = File.read(File.expand_path("../public/js/main.js", __dir__))
    palette_js = File.read(File.expand_path("../public/js/palette.js", __dir__))
    context_js = File.read(File.expand_path("../public/js/context.js", __dir__))
    composer_css = File.read(File.expand_path("../public/css/composer.css", __dir__))

    assert_includes goal_js, "export function readGoalModeAvailability()"
    assert_includes goal_js, "export function syncGoalModeAvailability()"
    assert_includes goal_js, "if (!select) return { available: false, forbidden: false, reason: GOAL_MODE_MANUAL_TITLE };"
    assert_includes goal_js, 'const available = select.dataset.modelCanApply === "true" && !forbidden;'
    assert_includes goal_js, "select.dataset.goalModeTitle"
    refute_includes goal_js, "els.btnGoalMode.disabled"
    assert_includes goal_js, 'els.btnGoalMode.setAttribute("aria-disabled", "true");'
    assert_includes goal_js, 'els.btnGoalMode.removeAttribute("aria-disabled");'

    sync_fn = goal_js[/export function syncGoalModeAvailability\(\) \{.*?\n\}/m]
    refute_nil sync_fn, "Expected syncGoalModeAvailability in goal.js"
    assert_includes sync_fn, 'showToast(reason, "warning");'

    {
      "GOAL_MODE_ENABLED_TITLE" => Rubik::Web::PartialPresenters::GOAL_MODE_ENABLED_TITLE,
      "GOAL_MODE_MANUAL_TITLE" => Rubik::Web::PartialPresenters::GOAL_MODE_MANUAL_TITLE,
      "GOAL_MODE_CONFIG_DISABLED_TITLE" => Rubik::Web::PartialPresenters::GOAL_MODE_CONFIG_DISABLED_TITLE
    }.each do |const_name, expected|
      js_match = goal_js[/export const #{const_name} = "([^"]+)";/, 1]
      assert_equal expected, js_match, "Expected #{const_name} in goal.js to match PartialPresenters::#{const_name}"
    end

    assert_includes main_js, 'if (target && target.id === "buffer-recovery")'
    assert_includes main_js, "syncGoalModeAvailability();"
    assert_includes palette_js, "if (setGoalMode(true) && els.promptInput) els.promptInput.focus();"

    reset_fn = context_js[/export function resetWorkspaceState\(\) \{.*?\n\}/m]
    refute_nil reset_fn, "Expected resetWorkspaceState in context.js"
    assert_includes reset_fn, "planOnly: false,"
    assert_includes reset_fn, "goalMode: false,"

    assert_includes composer_css, '.mode-pill:hover:not(:disabled):not([aria-disabled="true"])'
    assert_includes composer_css, ".mode-pill:disabled,"
    assert_includes composer_css, '.mode-pill[aria-disabled="true"]'
  end

  def test_events_reconnect_resyncs_transcript_and_history_with_stale_guards
    events_js = File.read(File.expand_path("../public/js/events.js", __dir__))

    assert_includes events_js, 'import { loadTranscriptPartial } from "./transcript.js";'
    assert_includes events_js, "let hasConnectedOnce = false;"

    reset_fn = events_js[/export function resetEventBridgeState\(\) \{.*?\n\}/m]
    refute_nil reset_fn, "Expected resetEventBridgeState in events.js"
    assert_includes reset_fn, "hasConnectedOnce = false;"

    connect_handler = events_js[/document\.addEventListener\("htmx:sse:after:connection",.*?\n  \}\);/m]
    refute_nil connect_handler, "Expected htmx:sse:after:connection handler in events.js"
    is_reconnect_idx = connect_handler.index("const isReconnect = hasConnectedOnce || state.sseDisconnected;")
    clear_idx = connect_handler.index("state.sseDisconnected = false;")
    refute_nil is_reconnect_idx, "Expected isReconnect computation in connection handler"
    refute_nil clear_idx, "Expected state.sseDisconnected reset in connection handler"
    assert_operator is_reconnect_idx, :<, clear_idx, "isReconnect must be computed before clearing sseDisconnected"
    assert_includes connect_handler, "hasConnectedOnce = true;"
    assert_includes connect_handler, "syncAfterReconnect({ isReconnect });"

    sync_fn = events_js[/async function syncAfterReconnect\(\{ isReconnect = false \} = \{\}\) \{.*?\n\}/m]
    refute_nil sync_fn, "Expected syncAfterReconnect in events.js"
    assert_includes sync_fn, "const chunkSeqAtStart = state.streamChunkSeq;"
    assert_includes sync_fn, "const isViewingActive = !state.viewingSessionId || state.viewingSessionId === activeSessionId;"
    assert_includes sync_fn, "if (!isReconnect || !isViewingActive) return;"
    assert_includes sync_fn, "if (!statusData.turn_active && state.streamChunkSeq === chunkSeqAtStart)"
    assert_includes sync_fn, "seq !== state.reconnectSyncSeq"
    assert_includes sync_fn, "state.turnEventSeq !== turnSeqAtStart"
    assert_includes sync_fn, "state.streamChunkSeq !== chunkSeqAtStart"
    assert_includes sync_fn, "Boolean(state.viewingSessionId && state.viewingSessionId !== activeSessionId)"
    assert_includes sync_fn, "await loadTranscriptPartial(activeSessionId, { isStale, keepEmptyHero: true });"
    assert_includes sync_fn, "if (!isStale()) refreshHistory();"
    assert_includes sync_fn, "if (!isStale()) await refreshPendingApprovals(activeSessionId, isStale);"

    approvals_fn = events_js[/async function refreshPendingApprovals\(activeSessionId, isStale\) \{.*?\n\}/m]
    refute_nil approvals_fn, "Expected refreshPendingApprovals in events.js"
    assert_includes approvals_fn, "/approvals"
    assert_includes approvals_fn, "renderApprovalCard(item)"
  end
end
