# frozen_string_literal: true

require "json"
require "tmpdir"
require "fileutils"
require_relative "test_helper"
require_relative "support/scripted_provider"

# Auto-apply gating surface: buffer-recovery attributes, state-lock rejection, mode broadcasts.
class TestGoalAutoApply < Minitest::Test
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

  def test_buffer_recovery_partial_and_auto_apply_render_goal_mode_attributes
    token = fetch_csrf_token
    headers = { "HTTP_HOST" => "127.0.0.1", "HTTP_X_CSRF_TOKEN" => token }

    get "/sessions/goal_session/partials/buffer_recovery", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 200, last_response.status
    assert_includes last_response.body, 'data-model-can-apply="false"'
    assert_includes last_response.body, 'data-model-apply-forbidden="false"'
    assert_includes last_response.body, %(data-goal-mode-title="#{Rubik::Web::PartialPresenters::GOAL_MODE_MANUAL_TITLE}")

    post "/sessions/goal_session/partials/buffer_recovery/auto_apply", { "mode" => "on_test" }, headers
    assert_equal 200, last_response.status
    assert_includes last_response.body, 'data-model-can-apply="true"'
    assert_includes last_response.body, 'data-model-apply-forbidden="false"'
    assert_includes last_response.body, %(data-goal-mode-title="#{Rubik::Web::PartialPresenters::GOAL_MODE_ENABLED_TITLE}")
  end

  def test_buffer_recovery_locals_duck_type_fallback_without_model_apply_methods
    minimal_stub = Struct.new(:id).new("stub-minimal")
    locals = Rubik::Web::PartialPresenters.buffer_recovery_locals(minimal_stub)
    assert_equal "manual", locals[:auto_apply_mode]
    assert_equal false, locals[:model_apply_forbidden]
    assert_equal false, locals[:model_can_apply]
    assert_equal Rubik::Web::PartialPresenters::GOAL_MODE_MANUAL_TITLE, locals[:goal_mode_title]

    can_apply_stub = Struct.new(:id) do
      def model_can_apply?
        true
      end
    end.new("stub-can-apply")
    locals = Rubik::Web::PartialPresenters.buffer_recovery_locals(can_apply_stub)
    assert_equal true, locals[:model_can_apply]
    assert_equal Rubik::Web::PartialPresenters::GOAL_MODE_ENABLED_TITLE, locals[:goal_mode_title]

    # When config prohibition is not exposed, defer to model_can_apply? (fail-closed).
    partial_stub = Struct.new(:id) do
      def auto_apply_mode
        "on_test"
      end

      def model_can_apply?
        false
      end
    end.new("stub-partial")
    locals = Rubik::Web::PartialPresenters.buffer_recovery_locals(partial_stub)
    assert_equal false, locals[:model_can_apply]
    assert_equal Rubik::Web::PartialPresenters::GOAL_MODE_MANUAL_TITLE, locals[:goal_mode_title]
  end

  def test_start_goal_rejects_under_state_lock_without_taking_turn_slot
    err = assert_raises(ArgumentError) { @session.start_goal("Must not run") }
    assert_includes err.message, "Auto-apply"
    refute @session.turn_active?
    refute @session.goal_active?
    assert_empty @provider.calls

    session_turns_src = File.read(File.expand_path("../lib/rubik/web/session_turns.rb", __dir__))
    assert_match(
      /def acquire_turn_slot!\(.*require_model_apply: false\).*?@state_mutex\.synchronize do.*?ensure_goal_mode_allowed_locked! if require_model_apply/m,
      session_turns_src
    )
  end

  def test_set_auto_apply_mode_broadcasts_buffer_updated_only_on_success
    queue = @session.broadcaster.subscribe

    assert_raises(ArgumentError) { @session.set_auto_apply_mode!("invalid_mode") }
    assert_empty drain_events(queue)

    @session.instance_variable_set(:@turn_active, true)
    assert_raises(Rubik::Web::Session::TurnInProgressError) { @session.set_auto_apply_mode!("on_test") }
    assert_empty drain_events(queue)
    @session.instance_variable_set(:@turn_active, false)

    assert_equal "on_test", @session.set_auto_apply_mode!("on_test")
    events = drain_events(queue)
    assert_equal 1, events.size
    assert_equal "buffer_updated", events.first[:event]
    assert_equal(
      { session_id: @session.id, action: "auto_apply_mode", mode: "on_test" },
      events.first[:data]
    )
  ensure
    @session.instance_variable_set(:@turn_active, false)
    @session&.broadcaster&.unsubscribe(queue) if defined?(queue) && queue
  end

  private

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
end
