# frozen_string_literal: true

require "json"
require "tmpdir"
require "fileutils"
require_relative "test_helper"
require_relative "support/scripted_provider"

# Goal-mode gating: index button availability and endpoint rejection by auto-apply mode.
class TestGoalGating < Minitest::Test
  include Rack::Test::Methods

  def setup
    @tmpdir = Dir.mktmpdir("rubik-web-goal-test")
    @snapshot_dir = File.join(@tmpdir, ".snapshots")
    @provider = ScriptedProvider.new(["Goal achieved: all done"])
    @session_manager = Rubik::Web::SessionManager.new(
      default_root_dir: @tmpdir,
      provider: @provider,
      model: "scripted-model",
      snapshot_dir: @snapshot_dir
    )
    @session = @session_manager.create(id: "goal_session")
    @rack_app = Rubik::Web::App.build(session_manager: @session_manager, sse_keepalive_interval: 0.1).freeze.app
  end

  def teardown
    @session_manager&.dispose_all!
    FileUtils.rm_rf(@tmpdir) if @tmpdir && Dir.exist?(@tmpdir)
  end

  def app
    @rack_app
  end

  def test_index_renders_goal_mode_controls
    get "/", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 200, last_response.status
    assert_includes last_response.body, 'id="btn-goal-mode"'
    assert_includes last_response.body, 'id="goal-banner"'
    assert_includes last_response.body, 'id="btn-goal-cancel"'
  end

  def test_index_disables_goal_mode_button_until_auto_apply_allows_model_apply
    get "/", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 200, last_response.status
    assert_goal_mode_button_unavailable(last_response.body, Rubik::Web::PartialPresenters::GOAL_MODE_MANUAL_TITLE)
    assert_includes last_response.body, 'data-model-can-apply="false"'
    assert_includes last_response.body, 'data-model-apply-forbidden="false"'
    assert_includes last_response.body, %(data-goal-mode-title="#{Rubik::Web::PartialPresenters::GOAL_MODE_MANUAL_TITLE}")

    session = @session_manager.default_session
    session.set_auto_apply_mode!("on_test")

    get "/", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 200, last_response.status
    assert_goal_mode_button_available(last_response.body, Rubik::Web::PartialPresenters::GOAL_MODE_ENABLED_TITLE)
    assert_includes last_response.body, 'data-model-can-apply="true"'
    assert_includes last_response.body, 'data-model-apply-forbidden="false"'
    assert_includes last_response.body, %(data-goal-mode-title="#{Rubik::Web::PartialPresenters::GOAL_MODE_ENABLED_TITLE}")

    # Switching back to manual marks the button aria-disabled again on render.
    session.set_auto_apply_mode!("manual")
    get "/", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_goal_mode_button_unavailable(last_response.body, Rubik::Web::PartialPresenters::GOAL_MODE_MANUAL_TITLE)
  end

  def test_goal_mode_stays_disabled_when_config_forbids_model_apply
    home_dir = File.join(@tmpdir, "home-forbidden")
    cfg_dir = File.join(home_dir, ".rubik")
    FileUtils.mkdir_p(cfg_dir)
    File.write(File.join(cfg_dir, "config.yml"), "buffer:\n  model_can_apply: false\n")

    config = Rubik::Config.new(root_dir: @tmpdir, home_dir: home_dir)
    manager = Rubik::Web::SessionManager.new(default_root_dir: @tmpdir, snapshot_dir: @snapshot_dir)
    session = manager.create(id: "forbidden-goal", root_dir: @tmpdir, config: config)
    session.set_auto_apply_mode!("always")

    refute session.model_can_apply?
    assert session.model_apply_forbidden_by_config?

    locals = Rubik::Web::PartialPresenters.buffer_recovery_locals(session)
    assert_equal false, locals[:model_can_apply]
    assert_equal true, locals[:model_apply_forbidden]
    assert_equal Rubik::Web::PartialPresenters::GOAL_MODE_CONFIG_DISABLED_TITLE, locals[:goal_mode_title]

    html = Rubik::Web::ViewRenderer.new.render_index(session: session, csrf_token: "tok")
    assert_goal_mode_button_unavailable(html, Rubik::Web::PartialPresenters::GOAL_MODE_CONFIG_DISABLED_TITLE)
    assert_includes html, 'data-model-can-apply="false"'
    assert_includes html, 'data-model-apply-forbidden="true"'
    assert_includes html, %(data-goal-mode-title="#{Rubik::Web::PartialPresenters::GOAL_MODE_CONFIG_DISABLED_TITLE}")
  ensure
    manager&.dispose_all!
  end

  def test_start_goal_rejects_manual_mode_on_json_and_partial_endpoints
    token = fetch_csrf_token
    post_json("/sessions/goal_session/goals", { goal: "Ship it" }, token)
    assert_equal 422, last_response.status
    body = JSON.parse(last_response.body)
    assert_includes body["error"], Rubik::Web::PartialPresenters::GOAL_MODE_MANUAL_TITLE
    assert_includes body["error"], "To fix,"
    assert_empty @provider.calls

    post "/sessions/goal_session/partials/turns",
         { "prompt" => "Ship it", "goal_mode" => "true" },
         { "HTTP_HOST" => "127.0.0.1", "HTTP_X_CSRF_TOKEN" => token }
    assert_equal 422, last_response.status
    triggers = JSON.parse(last_response.headers["hx-trigger"])
    assert_includes triggers.dig("rubik:turn-rejected", "error"), Rubik::Web::PartialPresenters::GOAL_MODE_MANUAL_TITLE
    assert_includes triggers.dig("rubik:toast", "message"), "To fix,"
    assert_empty @provider.calls
  end

  def test_start_goal_rejects_config_forbidden_model_apply_on_json_and_partial_endpoints
    home_dir = File.join(@tmpdir, "home-forbidden-api")
    cfg_dir = File.join(home_dir, ".rubik")
    FileUtils.mkdir_p(cfg_dir)
    File.write(File.join(cfg_dir, "config.yml"), "buffer:\n  model_can_apply: false\n")

    config = Rubik::Config.new(root_dir: @tmpdir, home_dir: home_dir)
    session = @session_manager.create(id: "goal_forbidden_api", config: config, provider: @provider)
    session.set_auto_apply_mode!("always")
    token = fetch_csrf_token

    post_json("/sessions/goal_forbidden_api/goals", { goal: "Ship it" }, token)
    assert_equal 422, last_response.status
    body = JSON.parse(last_response.body)
    assert_includes body["error"], Rubik::Web::PartialPresenters::GOAL_MODE_CONFIG_DISABLED_TITLE
    assert_includes body["error"], "To fix,"
    assert_empty @provider.calls

    post "/sessions/goal_forbidden_api/partials/turns",
         { "prompt" => "Ship it", "goal_mode" => "true" },
         { "HTTP_HOST" => "127.0.0.1", "HTTP_X_CSRF_TOKEN" => token }
    assert_equal 422, last_response.status
    triggers = JSON.parse(last_response.headers["hx-trigger"])
    assert_includes triggers.dig("rubik:turn-rejected", "error"), Rubik::Web::PartialPresenters::GOAL_MODE_CONFIG_DISABLED_TITLE
    assert_includes triggers.dig("rubik:toast", "message"), "To fix,"
    assert_empty @provider.calls
  end

  private

  def goal_mode_button_tag(html)
    tag = html[/<button\b[^>]*id="btn-goal-mode"[^>]*>/]
    refute_nil tag, "Expected #btn-goal-mode button in HTML"
    tag
  end

  def assert_goal_mode_button_unavailable(html, expected_title)
    tag = goal_mode_button_tag(html)
    assert_includes tag, 'aria-disabled="true"'
    assert_includes tag, %(title="#{expected_title}")
    refute_match(/\sdisabled(?:\s|=|>)/, tag.gsub(/"[^"]*"/, '""'))
  end

  def assert_goal_mode_button_available(html, expected_title)
    tag = goal_mode_button_tag(html)
    refute_includes tag, "aria-disabled="
    assert_includes tag, %(title="#{expected_title}")
    refute_match(/\sdisabled(?:\s|=|>)/, tag.gsub(/"[^"]*"/, '""'))
  end

  def post_json(path, body, token)
    post path, JSON.generate(body), {
      "HTTP_HOST" => "127.0.0.1",
      "CONTENT_TYPE" => "application/json",
      "HTTP_X_CSRF_TOKEN" => token
    }
  end
end
