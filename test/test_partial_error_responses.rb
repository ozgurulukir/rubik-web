# frozen_string_literal: true

require "fileutils"
require "json"
require "tmpdir"
require "uri"
require_relative "test_helper"

# Issue #75: htmx 4 swaps 4xx/5xx bodies into the DOM by default, so partial
# endpoint errors must be HTML (never Roda's :json hash) with an escaped toast.
class TestPartialErrorResponses < Minitest::Test
  include Rack::Test::Methods

  HOST_ENV = { "HTTP_HOST" => "127.0.0.1" }.freeze
  MARKUP = "<img onerror=alert(1)>"

  def setup
    @workspace_dir = Dir.mktmpdir("rubik-web-partial-errors-ws-")
    @session_manager = Rubik::Web::SessionManager.new(default_root_dir: @workspace_dir)
    @session = @session_manager.default_session
    @app_class = Rubik::Web::App.build(session_manager: @session_manager).freeze
  end

  def teardown
    @session_manager.dispose_all!
    FileUtils.rm_rf(@workspace_dir)
  end

  def app
    @app_class
  end

  def test_unknown_partial_returns_html_not_json
    get "/sessions/#{@session.id}/partials/does_not_exist", {}, HOST_ENV

    assert_equal 404, last_response.status
    assert_includes last_response.content_type, "text/html"
    assert_equal "", last_response.body
    assert_equal "Partial not found", toast["message"]
    assert_equal "error", toast["kind"]
  end

  def test_unknown_partial_post_returns_html_toast
    post "/sessions/#{@session.id}/partials/does_not_exist", {}, csrf_headers

    assert_equal 404, last_response.status
    assert_includes last_response.content_type, "text/html"
    assert_equal "Partial not found", toast["message"]
  end

  def test_approval_error_with_markup_returns_html_without_raw_markup
    post "/sessions/#{@session.id}/partials/approvals/nonexistent",
         { "decision" => MARKUP }, csrf_headers

    assert_equal 422, last_response.status
    assert_includes last_response.content_type, "text/html"
    refute_includes last_response.body, "<img"
    refute_includes last_response.body, MARKUP
    assert_equal "error", toast["kind"]
    refute_includes toast["message"], MARKUP
    assert_includes toast["message"], "&lt;img onerror=alert(1)&gt;"
    refute_includes last_response.headers.fetch("hx-trigger"), "<"
  end

  def test_missing_and_disposed_session_partials_return_html
    get "/sessions/missing_session/partials/buffer", {}, HOST_ENV

    assert_equal 404, last_response.status
    assert_includes last_response.content_type, "text/html"
    assert_equal "Session not found", toast["message"]
    refute_includes last_response.headers.fetch("hx-trigger"), "<"

    disposed = @session_manager.create(id: "disposed_partial_errors")
    disposed.dispose!

    get "/sessions/#{disposed.id}/partials/approvals/missing", {}, HOST_ENV

    assert_equal 410, last_response.status
    assert_includes last_response.content_type, "text/html"
    assert_equal "", last_response.body
    assert_equal "Session disposed", toast["message"]
    refute_includes last_response.headers.fetch("hx-trigger"), "<"

    get "/sessions/missing_session/partials/does_not_exist/extra", {}, HOST_ENV

    assert_equal 404, last_response.status
    assert_includes last_response.content_type, "text/html"
    assert_equal "Session not found", toast["message"]

    get "/sessions/#{disposed.id}/partials/does_not_exist/extra", {}, HOST_ENV

    assert_equal 410, last_response.status
    assert_includes last_response.content_type, "text/html"
    assert_equal "Session disposed", toast["message"]
  end

  def test_markup_in_session_id_returns_html_toast_without_raw_markup
    encoded_id = URI.encode_www_form_component(MARKUP).gsub("+", "%20")
    get "/sessions/#{encoded_id}/partials/buffer", {}, HOST_ENV

    assert_equal 404, last_response.status
    assert_includes last_response.content_type, "text/html"
    assert_equal "Session not found", toast["message"]
    refute_includes last_response.headers.fetch("hx-trigger"), "<"
  end

  def test_transcript_invalid_id_with_markup_escapes_toast
    get "/sessions/#{@session.id}/partials/transcript", { "target" => MARKUP }, HOST_ENV

    assert_equal 400, last_response.status
    assert_includes last_response.content_type, "text/html"
    assert_equal "", last_response.body
    assert_equal "error", toast["kind"]
    assert_includes toast["message"], "&lt;img onerror=alert(1)&gt;"
    refute_includes toast["message"], MARKUP
    refute_includes last_response.headers.fetch("hx-trigger"), "<"
  end

  def test_unmatched_verbs_and_extra_segments_return_html_toast
    [
      [:get, "/partials/sessions/new"],
      [:delete, "/partials/quality_actions"],
      [:get, "/partials/tool_card"],
      [:get, "/partials/does_not_exist/extra"],
      [:get, "/partials/"]
    ].each do |verb, suffix|
      path = "/sessions/#{@session.id}#{suffix}"
      headers = verb == :get ? HOST_ENV : csrf_headers
      send(verb, path, {}, headers)

      assert_equal 404, last_response.status, "Expected 404 for #{verb.to_s.upcase} #{suffix}"
      assert_includes last_response.content_type, "text/html"
      assert_equal "", last_response.body
      assert_equal "Partial not found", toast["message"], "Expected toast for #{verb.to_s.upcase} #{suffix}"
      refute_includes last_response.headers.fetch("hx-trigger"), "<"
    end
  end

  def test_transcript_not_found_partial_returns_html
    get "/sessions/#{@session.id}/partials/transcript?target=missing_transcript", {}, HOST_ENV

    assert_equal 404, last_response.status
    assert_includes last_response.content_type, "text/html"
    assert_equal "", last_response.body
    assert_equal "error", toast["kind"]
  end

  def test_json_api_errors_remain_json
    get "/sessions/missing_session/status", {}, HOST_ENV

    assert_equal 404, last_response.status
    assert_includes last_response.content_type, "application/json"
    assert_equal "Session not found", JSON.parse(last_response.body)["error"]

    post "/sessions/#{@session.id}/approvals/nonexistent",
         JSON.generate(decision: "bad"), csrf_headers.merge("CONTENT_TYPE" => "application/json")

    assert_equal 400, last_response.status
    assert_includes last_response.content_type, "application/json"
    assert_includes JSON.parse(last_response.body)["error"], "Invalid decision"
  end

  private

  def csrf_headers
    HOST_ENV.merge("HTTP_X_CSRF_TOKEN" => fetch_csrf_token)
  end

  def toast
    triggers = JSON.parse(last_response.headers.fetch("hx-trigger"))
    triggers.fetch("rubik:toast")
  end
end
