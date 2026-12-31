# frozen_string_literal: true

require "json"
require "tmpdir"
require "fileutils"
require_relative "test_helper"
require_relative "support/scripted_provider"

# Goal-mode staged-only contract (upstream rubik#1337): goal mode stays
# startable with buffer.model_can_apply: false and surfaces honest warnings at
# start and completion while operator apply approval remains enforced.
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
    assert_goal_mode_button(last_response.body, Rubik::Web::PartialPresenters::GOAL_MODE_MANUAL_TITLE, staged_only: true)
  end

  def test_goal_mode_button_surfaces_staged_only_warning_until_auto_apply_allows_model_apply
    get "/", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 200, last_response.status
    assert_goal_mode_button(last_response.body, Rubik::Web::PartialPresenters::GOAL_MODE_MANUAL_TITLE, staged_only: true)
    assert_includes last_response.body, 'data-model-can-apply="false"'
    assert_includes last_response.body, 'data-model-apply-forbidden="false"'
    assert_includes last_response.body, %(data-goal-mode-title="#{Rubik::Web::PartialPresenters::GOAL_MODE_MANUAL_TITLE}")

    session = @session_manager.default_session
    session.set_auto_apply_mode!("on_test")

    get "/", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 200, last_response.status
    assert_goal_mode_button(last_response.body, Rubik::Web::PartialPresenters::GOAL_MODE_ENABLED_TITLE, staged_only: false)
    assert_includes last_response.body, 'data-model-can-apply="true"'
    assert_includes last_response.body, 'data-goal-staged-only="false"'
    assert_includes last_response.body, %(data-goal-mode-title="#{Rubik::Web::PartialPresenters::GOAL_MODE_ENABLED_TITLE}")

    session.set_auto_apply_mode!("manual")
    get "/", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_goal_mode_button(last_response.body, Rubik::Web::PartialPresenters::GOAL_MODE_MANUAL_TITLE, staged_only: true)
  end

  def test_config_forbidden_model_apply_keeps_goal_mode_startable_with_honest_warning
    home_dir = File.join(@tmpdir, "home-forbidden")
    cfg_dir = File.join(home_dir, ".rubik")
    FileUtils.mkdir_p(cfg_dir)
    File.write(File.join(cfg_dir, "config.yml"), "buffer:\n  model_can_apply: false\n")

    config = Rubik::Config.new(root_dir: @tmpdir, home_dir: home_dir)
    manager = Rubik::Web::SessionManager.new(default_root_dir: @tmpdir, snapshot_dir: @snapshot_dir)
    session = manager.create(id: "forbidden-goal", root_dir: @tmpdir, config: config, provider: @provider)
    session.set_auto_apply_mode!("always")

    refute session.model_can_apply?
    assert session.model_apply_forbidden_by_config?
    assert_equal false, session.goal_apply_contract[:model_can_apply]

    locals = Rubik::Web::PartialPresenters.buffer_recovery_locals(session)
    assert_equal false, locals[:model_can_apply]
    assert_equal true, locals[:model_apply_forbidden]
    assert_equal Rubik::Web::PartialPresenters::GOAL_MODE_CONFIG_DISABLED_TITLE, locals[:goal_mode_title]

    html = Rubik::Web::ViewRenderer.new.render_index(session: session, csrf_token: "tok")
    assert_goal_mode_button(html, Rubik::Web::PartialPresenters::GOAL_MODE_CONFIG_DISABLED_TITLE, staged_only: true)
    assert_includes html, 'data-model-can-apply="false"'
    assert_includes html, 'data-model-apply-forbidden="true"'

    queue = session.broadcaster.subscribe
    worker = session.start_goal("Ship it")
    assert worker.join(5)
    events = drain_events(queue)
    started = events.find { |ev| ev[:event] == "goal_started" }
    assert_equal false, started[:data][:model_can_apply]
    assert_equal true, started[:data][:staged_only]
    assert_equal Rubik::Web::PartialPresenters::GOAL_MODE_CONFIG_DISABLED_TITLE, started[:data][:warning]
    completed = events.find { |ev| ev[:event] == "goal_completed" }
    assert_equal "completed", completed[:data][:status]
    refute completed[:data].key?(:warning)
  ensure
    session&.broadcaster&.unsubscribe(queue) if defined?(queue) && queue
    manager&.dispose_all!
  end

  def test_start_goal_in_manual_mode_warns_honestly_when_staged_edits_are_unapplied
    token = fetch_csrf_token
    queue = @session.broadcaster.subscribe
    @session.buffer_manager.write("staged.rb", "puts :staged\n")

    post_json("/sessions/goal_session/goals", { goal: "Ship it" }, token)
    assert_equal 202, last_response.status
    assert_equal "accepted", JSON.parse(last_response.body)["status"]
    wait_until(timeout: 5.0) { !@session.turn_active? }

    events = drain_events(queue)
    started = events.find { |ev| ev[:event] == "goal_started" }
    assert_equal false, started[:data][:model_can_apply]
    assert_equal true, started[:data][:staged_only]
    assert_equal Rubik::Web::PartialPresenters::GOAL_MODE_MANUAL_TITLE, started[:data][:warning]

    completed = events.find { |ev| ev[:event] == "goal_completed" }
    assert_equal "completed", completed[:data][:status]
    assert_equal Rubik::Buffer::ApplyContract.unapplied_goal_warning(["staged.rb"]), completed[:data][:warning]
    assert_includes completed[:data][:warning], "(buffer.model_can_apply: false)"
    assert_includes completed[:data][:warning], "1 unapplied edit(s)"
    assert_equal ["staged.rb"], @session.goal_apply_contract[:dirty_files]
    refute File.exist?(File.join(@tmpdir, "staged.rb")), "Manual mode must not auto-apply staged edits"
  ensure
    @session&.broadcaster&.unsubscribe(queue) if defined?(queue) && queue
  end

  def test_partial_turns_accepts_goal_mode_in_manual_mode
    token = fetch_csrf_token
    post "/sessions/goal_session/partials/turns",
         { "prompt" => "Ship it", "goal_mode" => "true" },
         { "HTTP_HOST" => "127.0.0.1", "HTTP_X_CSRF_TOKEN" => token }
    assert_equal 202, last_response.status
    triggers = JSON.parse(last_response.headers["hx-trigger"])
    assert_equal true, triggers.dig("rubik:turn-accepted", "goal_mode")
    wait_until(timeout: 5.0) { !@session.turn_active? }
  end

  def test_goal_banner_surfaces_staged_only_warning_while_goal_active
    @session.define_singleton_method(:goal_active?) { true }
    @session.define_singleton_method(:goal_snapshot) do
      { goal: "Ship it", status: "running", steps: 2, max_steps: 10 }
    end
    get "/sessions/goal_session/partials/goal", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 200, last_response.status
    assert_includes last_response.body, "Goal in progress (staged only)"
    assert_includes last_response.body, Rack::Utils.escape_html(Rubik::Web::PartialPresenters::GOAL_MODE_MANUAL_TITLE)
    assert_includes last_response.body, "2 / 10 steps"
  end

  private

  def goal_mode_button_tag(html)
    tag = html[/<button\b[^>]*id="btn-goal-mode"[^>]*>/]
    refute_nil tag, "Expected #btn-goal-mode button in HTML"
    tag
  end

  def assert_goal_mode_button(html, expected_title, staged_only:)
    tag = goal_mode_button_tag(html)
    refute_includes tag, "aria-disabled="
    assert_includes tag, %(title="#{expected_title}")
    assert_includes tag, %(data-goal-staged-only="#{staged_only}")
    refute_match(/\sdisabled(?:\s|=|>)/, tag.gsub(/"[^"]*"/, '""'))
  end

  def drain_events(queue)
    events = []
    loop do
      event = queue.pop(true)
      break if event == Rubik::Web::Broadcaster::CLOSE_SENTINEL

      events << event
    rescue ThreadError
      break
    end
    events
  end

  def post_json(path, body, token)
    post path, JSON.generate(body), {
      "HTTP_HOST" => "127.0.0.1",
      "CONTENT_TYPE" => "application/json",
      "HTTP_X_CSRF_TOKEN" => token
    }
  end
end
