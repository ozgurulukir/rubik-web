# frozen_string_literal: true

require "fileutils"
require "tmpdir"
require_relative "test_helper"

class TestPartials < Minitest::Test
  include Rack::Test::Methods

  def setup
    @tmpdir = Dir.mktmpdir("rubik-web-partials-")
    @session_manager = Rubik::Web::SessionManager.new(default_root_dir: @tmpdir)
    @rack_app = Rubik::Web::App.build(session_manager: @session_manager).freeze.app
  end

  def teardown
    @session_manager&.dispose_all!
    FileUtils.rm_rf(@tmpdir) if @tmpdir
  end

  def app
    @rack_app
  end

  def test_render_partial_escapes_html_values
    renderer = Rubik::Web::ViewRenderer.new
    html = renderer.render_partial(
      "session_badge",
      session_id: 's"<script>alert(1)</script>',
      workspace_name: "<b>ws</b>",
      active_model: "model&test"
    )

    refute_includes html, "<script>"
    assert_includes html, "&lt;script&gt;alert(1)&lt;/script&gt;"
    assert_includes html, "&lt;b&gt;ws&lt;/b&gt;"
    assert_includes html, "model&amp;test"
  end

  def test_render_partial_rejects_traversal_and_invalid_names
    renderer = Rubik::Web::ViewRenderer.new

    ["../index", "foo/bar", "_session_badge", "SessionBadge", "", "session_badge.erb"].each do |bad_name|
      assert_raises(Rubik::Web::ViewRenderer::UnknownPartialError, "Expected #{bad_name.inspect} to be rejected") do
        renderer.render_partial(bad_name, {})
      end
    end
  end

  def test_render_partial_rejects_reserved_or_invalid_local_names
    renderer = Rubik::Web::ViewRenderer.new

    assert_raises(ArgumentError) { renderer.render_partial("session_badge", h: "override") }
    assert_raises(ArgumentError) { renderer.render_partial("session_badge", "bad-key": "value") }
  end

  def test_render_partial_allows_loop_variable_names_without_clobbering_binding
    views_dir = File.join(@tmpdir, "views_locals")
    partials_dir = File.join(views_dir, "partials")
    FileUtils.mkdir_p(partials_dir)
    File.write(File.join(views_dir, "index.erb"), "")
    File.write(File.join(partials_dir, "_kv.erb"), "<%= h(ctx_binding) %>:<%= h(key) %>=<%= h(value) %>")

    renderer = Rubik::Web::ViewRenderer.new(views_root: views_dir)
    html = renderer.render_partial("kv", ctx_binding: "ctx", key: "name", value: "<b>v</b>")

    assert_equal "ctx:name=&lt;b&gt;v&lt;/b&gt;", html
  end

  def test_render_partial_rejects_symlink_escape_outside_partials_root
    views_dir = File.join(@tmpdir, "views_symlink")
    partials_dir = File.join(views_dir, "partials")
    FileUtils.mkdir_p(partials_dir)
    File.write(File.join(views_dir, "index.erb"), "")
    outside_file = File.join(@tmpdir, "secret.erb")
    File.write(outside_file, "SECRET")
    File.symlink(outside_file, File.join(partials_dir, "_escaped.erb"))

    renderer = Rubik::Web::ViewRenderer.new(views_root: views_dir)

    assert_raises(Rubik::Web::ViewRenderer::UnknownPartialError) do
      renderer.render_partial("escaped", {})
    end
  end

  def test_get_session_partial_returns_html_with_no_store
    session = @session_manager.default_session
    get "/sessions/#{session.id}/partials/session_badge", {}, { "HTTP_HOST" => "localhost:4567" }

    assert_equal 200, last_response.status
    assert_equal "text/html; charset=utf-8", last_response.content_type
    assert_equal "no-store", last_response.headers["cache-control"]
    assert_nil last_response.headers["etag"]
    assert_includes last_response.body, %(data-session-id="#{session.id}")
    assert_includes last_response.body, File.basename(@tmpdir)
  end

  def test_get_session_partial_escapes_dynamic_values_over_http
    session = @session_manager.create(id: "sess_xss_check")
    session.define_singleton_method(:active_model) { "<script>alert(1)</script>" }

    get "/sessions/#{session.id}/partials/session_badge", {}, { "HTTP_HOST" => "localhost:4567" }

    assert_equal 200, last_response.status
    refute_includes last_response.body, "<script>"
    assert_includes last_response.body, "&lt;script&gt;alert(1)&lt;/script&gt;"
  end

  def test_get_session_partial_rejects_unknown_and_traversal_names
    session = @session_manager.default_session

    [
      "/sessions/#{session.id}/partials/does_not_exist",
      "/sessions/#{session.id}/partials/..%2Findex",
      "/sessions/#{session.id}/partials/session_badge/extra"
    ].each do |path|
      get path, {}, { "HTTP_HOST" => "localhost:4567" }
      assert_equal 404, last_response.status, "Expected 404 for #{path}"
    end
  end

  def test_get_session_partial_returns_404_for_unknown_and_410_for_disposed_session
    get "/sessions/missing_session/partials/session_badge", {}, { "HTTP_HOST" => "localhost:4567" }
    assert_equal 404, last_response.status

    session = @session_manager.create(id: "sess_disposed_partial")
    session.dispose!

    get "/sessions/#{session.id}/partials/session_badge", {}, { "HTTP_HOST" => "localhost:4567" }
    assert_equal 410, last_response.status
  end

  def test_post_session_partial_enforces_csrf
    session = @session_manager.default_session
    post "/sessions/#{session.id}/partials/session_badge", {}, { "HTTP_HOST" => "localhost:4567" }

    assert_equal 403, last_response.status
  end

  def test_json_status_route_remains_intact_alongside_partials
    session = @session_manager.default_session
    get "/sessions/#{session.id}/status", {}, { "HTTP_HOST" => "localhost:4567" }

    assert_equal 200, last_response.status
    assert_includes last_response.content_type, "application/json"
  end
end
