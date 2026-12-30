# frozen_string_literal: true

require_relative "test_helper"
require "tmpdir"
require "fileutils"

class TestFrontendHtmx < Minitest::Test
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
end
