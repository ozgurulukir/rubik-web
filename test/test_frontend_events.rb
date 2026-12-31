# frozen_string_literal: true

require_relative "test_helper"
require "tmpdir"
require "fileutils"

class TestFrontendEvents < Minitest::Test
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

  # CodeQL js/superfluous-trailing-arguments: handlers that declare `data`
  # must receive it from events.js, and zero-parameter handlers must not.
  def test_goal_event_handlers_receive_declared_arguments_only
    events_js = File.read(File.expand_path("../public/js/events.js", __dir__))
    goal_js = File.read(File.expand_path("../public/js/goal.js", __dir__))

    assert_includes goal_js, "export function handleGoalStarted(_data) {"
    assert_includes goal_js, "export function handleGoalProgress() {"
    assert_includes events_js, 'if (eventName === "goal_started") handleGoalStarted(data);'
    assert_includes events_js, 'else if (eventName === "goal_progress") handleGoalProgress();'
    refute_includes events_js, "handleGoalStarted()"
    refute_includes events_js, "handleGoalProgress(data)"
  end

  def test_goal_mode_staged_only_warning_syncs_on_buffer_recovery_swap
    goal_js = File.read(File.expand_path("../public/js/goal.js", __dir__))
    main_js = File.read(File.expand_path("../public/js/main.js", __dir__))
    palette_js = File.read(File.expand_path("../public/js/palette.js", __dir__))
    context_js = File.read(File.expand_path("../public/js/context.js", __dir__))
    composer_css = File.read(File.expand_path("../public/css/composer.css", __dir__))

    assert_includes goal_js, "export function readGoalModeAvailability()"
    assert_includes goal_js, "export function syncGoalModeAvailability()"
    assert_includes goal_js, "if (!select) return { modelCanApply: false, forbidden: false, reason: GOAL_MODE_MANUAL_TITLE };"
    assert_includes goal_js, 'const modelCanApply = select.dataset.modelCanApply === "true" && !forbidden;'
    assert_includes goal_js, "select.dataset.goalModeTitle"
    refute_includes goal_js, "els.btnGoalMode.disabled"
    refute_includes goal_js, 'els.btnGoalMode.setAttribute("aria-disabled", "true");'
    assert_includes goal_js, 'els.btnGoalMode.removeAttribute("aria-disabled");'
    assert_includes goal_js, "els.btnGoalMode.dataset.goalStagedOnly = String(!modelCanApply);"
    refute_includes goal_js, 'if (data && data.warning) appendNotice(data.warning, "warning");'
    assert_includes goal_js, 'const notice = data.warning || (status === "completed"'

    started_fn = goal_js[/export function handleGoalStarted\(_data\) \{.*?\n\}/m]
    refute_nil started_fn, "Expected handleGoalStarted in goal.js"
    refute_includes started_fn, "appendNotice"

    sync_fn = goal_js[/export function syncGoalModeAvailability\(\) \{.*?\n\}/m]
    refute_nil sync_fn, "Expected syncGoalModeAvailability in goal.js"
    refute_includes sync_fn, "showToast"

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

    assert_includes composer_css, '.mode-pill[data-goal-staged-only="true"]:not([aria-pressed="true"])'
    assert_includes composer_css, '.mode-pill:hover:not(:disabled):not([aria-disabled="true"])'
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
