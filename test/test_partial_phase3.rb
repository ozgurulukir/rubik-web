# frozen_string_literal: true

require "fileutils"
require "json"
require "tmpdir"
require_relative "test_helper"

class TestPartialPhase3 < Minitest::Test
  include Rack::Test::Methods

  HOST_ENV = { "HTTP_HOST" => "127.0.0.1" }.freeze

  def setup
    @workspace_dir = Dir.mktmpdir("rubik-web-p3-ws-")
    @other_workspace_dir = Dir.mktmpdir("rubik-web-p3-ws2-")
    @home_dir = Dir.mktmpdir("rubik-web-p3-home-")
    @sessions_dir = Dir.mktmpdir("rubik-web-p3-sessions-")
    @snapshot_dir = Dir.mktmpdir("rubik-web-p3-snap-")
    @config = Rubik::Config.new(root_dir: @workspace_dir, home_dir: @home_dir)
    @session_manager = Rubik::Web::SessionManager.new(
      default_root_dir: @workspace_dir,
      config: @config,
      sessions_dir: @sessions_dir,
      snapshot_dir: @snapshot_dir
    )
    @session = @session_manager.default_session
    @rack_app = Rubik::Web::App.build(session_manager: @session_manager, sessions_dir: @sessions_dir).freeze.app
  end

  def teardown
    @session_manager&.dispose_all!
    [@workspace_dir, @other_workspace_dir, @home_dir, @sessions_dir, @snapshot_dir].each do |dir|
      FileUtils.rm_rf(dir) if dir && Dir.exist?(dir)
    end
  end

  def app
    @rack_app
  end

  def test_workspace_id_is_deterministic_safe_and_never_leaks_path
    wid1 = Rubik::Web::SessionManager.workspace_id_for(@workspace_dir)
    wid2 = Rubik::Web::SessionManager.workspace_id_for(@workspace_dir)
    wid_other = Rubik::Web::SessionManager.workspace_id_for(@other_workspace_dir)

    assert_equal wid1, wid2
    refute_equal wid1, wid_other
    assert_match(/\A[0-9a-f]{12}\z/, wid1)
    refute_includes wid1, File.basename(@workspace_dir)
  end

  def test_url_based_session_and_workspace_routes_serve_shell_and_enforce_guards
    wid = Rubik::Web::SessionManager.workspace_id_for(@workspace_dir)
    other = @session_manager.create(id: "sess_ws2_p3", root_dir: @other_workspace_dir)
    other_wid = Rubik::Web::SessionManager.workspace_id_for(@other_workspace_dir)

    get "/sessions/#{@session.id}", {}, HOST_ENV
    assert_equal 200, last_response.status
    assert_equal "no-store", last_response.headers["cache-control"]
    assert_includes last_response.body, %(data-workspace-id="#{wid}")
    assert_includes last_response.body, %(data-session-id="#{@session.id}")
    assert_equal 1, last_response.body.scan("hx-sse:connect=").length
    assert_includes last_response.body, %(hx-sse:connect="/sessions/#{@session.id}/events")

    get "/workspaces/#{other_wid}/sessions/#{other.id}", {}, HOST_ENV
    assert_equal 200, last_response.status
    assert_equal "no-store", last_response.headers["cache-control"]
    assert_includes last_response.body, %(data-workspace-id="#{other_wid}")
    assert_includes last_response.body, %(data-session-id="#{other.id}")

    get "/workspaces/#{wid}/sessions/#{other.id}", {}, HOST_ENV
    assert_equal 404, last_response.status

    get "/sessions/missing_sess_p3", {}, HOST_ENV
    assert_equal 404, last_response.status

    disposed = @session_manager.create(id: "sess_disposed_p3")
    disposed.dispose!
    get "/sessions/#{disposed.id}", {}, HOST_ENV
    assert_equal 410, last_response.status
    get "/workspaces/#{wid}/sessions/#{disposed.id}", {}, HOST_ENV
    assert_equal 410, last_response.status
  end

  def test_tool_card_partial_enforces_csrf_escapes_and_redacts_secrets
    post "/sessions/#{@session.id}/partials/tool_card", { "name" => "read_file" }, HOST_ENV
    assert_equal 403, last_response.status

    secret = "sk-ant-api03-#{'t' * 30}"
    headers = csrf_headers.merge("CONTENT_TYPE" => "application/json")
    ["0", "false", 0, false, nil, ""].each do |falsy|
      locals = Rubik::Web::PartialPresenters::Timeline.tool_card_locals(
        { name: "read_file", is_result: falsy, error: falsy }
      )
      assert_equal false, locals[:has_output], "Expected #{falsy.inspect} to be falsy for is_result"
      assert_equal "running", locals[:status_kind], "Expected #{falsy.inspect} to be falsy for error"
    end

    post "/sessions/#{@session.id}/partials/tool_card", JSON.generate(
      tool_call_id: "call_1",
      name: "read_file",
      arguments: { path: "lib/<evil>.rb", token: secret }
    ), headers

    assert_equal 200, last_response.status
    assert_equal "text/html; charset=utf-8", last_response.content_type
    assert_equal "no-store", last_response.headers["cache-control"]
    refute_includes last_response.body, "<evil>"
    refute_includes last_response.body, secret
    assert_includes last_response.body, "Reading"
    assert_includes last_response.body, "&lt;evil&gt;.rb"
    assert_includes last_response.body, "is-running"

    post "/sessions/#{@session.id}/partials/tool_card", JSON.generate(
      tool_call_id: "call_1",
      name: "read_file",
      is_result: true,
      output: "API_KEY=#{secret} <script>x()</script>"
    ), headers

    assert_equal 200, last_response.status
    refute_includes last_response.body, secret
    refute_includes last_response.body, "<script>"
    assert_includes last_response.body, "***MASKED***"
    assert_includes last_response.body, "is-done"
    refute_includes last_response.body, "tool-output-section hidden"
  end

  def test_message_partial_escapes_redacts_and_handles_notices
    post "/sessions/#{@session.id}/partials/message", { "role" => "user", "content" => "hi" }, HOST_ENV
    assert_equal 403, last_response.status

    secret = "sk-ant-api03-#{'m' * 30}"
    headers = csrf_headers.merge("CONTENT_TYPE" => "application/json")

    post "/sessions/#{@session.id}/partials/message", JSON.generate(
      role: "user",
      content: "Hello <b>world</b> #{secret}"
    ), headers
    assert_equal 200, last_response.status
    assert_includes last_response.body, "message-user"
    assert_includes last_response.body, 'data-markdown-raw="true"'
    assert_includes last_response.body, "&lt;b&gt;world&lt;/b&gt;"
    refute_includes last_response.body, secret

    post "/sessions/#{@session.id}/partials/message", JSON.generate(
      role: "notice",
      kind: "error",
      content: "Boom <img src=x>"
    ), headers
    assert_equal 200, last_response.status
    assert_includes last_response.body, "notice-error"
    assert_includes last_response.body, "notice-dismiss"
    refute_includes last_response.body, "<img"

    post "/sessions/#{@session.id}/partials/message", JSON.generate(
      role: "notice",
      kind: "info",
      content: "All good"
    ), headers
    assert_equal 200, last_response.status
    assert_includes last_response.body, "notice-info"
    refute_includes last_response.body, "notice-dismiss"
  end

  def test_transcript_partial_renders_empty_paired_tools_preview_and_escaping
    get "/sessions/#{@session.id}/partials/transcript", {}, HOST_ENV
    assert_equal 200, last_response.status
    assert_equal "no-store", last_response.headers["cache-control"]
    assert_includes last_response.body, "timeline-empty"
    assert_includes last_response.body, "New conversation"

    lines = [
      { type: "user_turn", payload: { content: "Inspect <script>alert(1)</script> app.rb" } },
      { type: "tool_call", payload: { tool: "read_file", call_id: "c1", args: { path: "app.rb" } } },
      { type: "tool_result", payload: { tool: "read_file", call_id: "c1", status: "ok", output: "puts :hi" } },
      { type: "assistant_response", payload: { content: "Looks clean." } }
    ]
    File.write(File.join(@sessions_dir, "#{@session.id}.jsonl"), "#{lines.map { |l| JSON.generate(l) }.join("\n")}\n")

    get "/sessions/#{@session.id}/partials/transcript", {}, HOST_ENV
    assert_equal 200, last_response.status
    assert_equal 1, last_response.body.scan("class=\"tool-card\"").length
    refute_includes last_response.body, "<script>"
    assert_includes last_response.body, "&lt;script&gt;alert(1)&lt;/script&gt;"
    assert_includes last_response.body, "puts :hi"
    assert_includes last_response.body, "is-done"
    assert_includes last_response.body, 'id="conversation-title"'
    refute_includes last_response.body, "Previewing read-only transcript"

    other_path = File.join(@sessions_dir, "sess_preview_p3.jsonl")
    File.write(other_path, "#{JSON.generate(type: 'user_turn', payload: { content: 'Old note' })}\n")
    get "/sessions/#{@session.id}/partials/transcript?target=sess_preview_p3", {}, HOST_ENV
    assert_equal 200, last_response.status
    assert_includes last_response.body, "Old note"
    assert_includes last_response.body, "Previewing read-only transcript (sess_preview_p3)"

    get "/sessions/#{@session.id}/partials/transcript?target=does_not_exist", {}, HOST_ENV
    assert_equal 404, last_response.status
  end

  def test_models_and_model_switch_partials_render_accessible_listbox_with_csrf
    get "/sessions/#{@session.id}/partials/models", {}, HOST_ENV
    assert_equal 200, last_response.status
    assert_equal "no-store", last_response.headers["cache-control"]
    assert_includes last_response.body, 'id="model-select-label"'
    assert_includes last_response.body, 'hx-swap-oob="true"'

    post "/sessions/#{@session.id}/partials/model", { "model" => "gpt-4.1" }, HOST_ENV
    assert_equal 403, last_response.status

    @config.set("models.default", { "provider" => "openai", "name" => "gpt-4.1" })
    headers = csrf_headers
    post "/sessions/#{@session.id}/partials/model", { "model" => "gpt-4.1" }, headers
    assert_equal 200, last_response.status
    assert_includes last_response.body, "gpt-4.1"
    triggers = JSON.parse(last_response.headers["hx-trigger"])
    assert_equal "gpt-4.1", triggers.dig("rubik:model-switched", "active_model")

    post "/sessions/#{@session.id}/partials/model", {}, headers
    assert_equal 422, last_response.status
  end

  def test_turns_and_cancel_partials_enforce_csrf_validation_and_disposed_state
    post "/sessions/#{@session.id}/partials/turns", { "prompt" => "hello" }, HOST_ENV
    assert_equal 403, last_response.status
    post "/sessions/#{@session.id}/partials/cancel", {}, HOST_ENV
    assert_equal 403, last_response.status

    headers = csrf_headers
    post "/sessions/#{@session.id}/partials/turns", { "prompt" => "   " }, headers
    assert_equal 422, last_response.status
    triggers = JSON.parse(last_response.headers["hx-trigger"])
    assert_equal 422, triggers.dig("rubik:turn-rejected", "status")

    post "/sessions/#{@session.id}/partials/cancel", {}, headers
    assert_equal 200, last_response.status
    assert_equal false, JSON.parse(last_response.headers["hx-trigger"]).dig("rubik:turn-cancel-result", "cancelled")

    disposed = @session_manager.create(id: "sess_disposed_p3_actions")
    disposed.dispose!
    get "/sessions/#{disposed.id}/partials/transcript", {}, HOST_ENV
    assert_equal 410, last_response.status
    get "/sessions/#{disposed.id}/partials/models", {}, HOST_ENV
    assert_equal 410, last_response.status
    ["tool_card", "message", "model", "turns", "cancel"].each do |action|
      post "/sessions/#{disposed.id}/partials/#{action}", {}, headers
      assert_equal 410, last_response.status, "Expected 410 for disposed POST #{action}"
    end
  end

  def test_existing_json_endpoints_remain_intact_alongside_phase3_partials
    ["/sessions/#{@session.id}/models", "/sessions/#{@session.id}/transcript", "/sessions/#{@session.id}/status"].each do |path|
      get path, {}, HOST_ENV
      assert_equal 200, last_response.status, "Expected 200 for JSON GET #{path}"
      assert_includes last_response.content_type, "application/json"
    end
  end

  private

  def csrf_headers
    HOST_ENV.merge("HTTP_X_CSRF_TOKEN" => fetch_csrf_token)
  end
end
