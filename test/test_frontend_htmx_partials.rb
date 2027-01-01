# frozen_string_literal: true

require_relative "test_helper"
require "tmpdir"
require "fileutils"

class TestFrontendHtmxPartials < Minitest::Test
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
    sidebar_erb = File.read(File.join(views_root, "partials", "_sidebar.erb"))
    stream_pane_erb = File.read(File.join(views_root, "partials", "_stream_pane.erb"))
    review_pane_erb = File.read(File.join(views_root, "partials", "_review_pane.erb"))
    changes_panel_erb = File.read(File.join(views_root, "partials", "_changes_panel.erb"))
    assert_includes index_erb, 'data-workspace-id="<%= h(workspace_id) %>"'
    assert_includes index_erb, 'data-session-id="<%= h(session_id) %>"'
    assert_includes index_erb, 'id="sse-bridge"'
    assert_includes index_erb, 'hx-sse:connect="/sessions/<%= h(session_id) %>/events"'
    assert_includes stream_pane_erb, 'hx-post="/sessions/<%= h(session_id) %>/partials/turns"'
    assert_includes stream_pane_erb, 'hx-disable="find button[type=submit]"'
    assert_includes stream_pane_erb, 'hx-get="/sessions/<%= h(session_id) %>/partials/models"'
    assert_includes stream_pane_erb, 'hx-post="/sessions/<%= h(session_id) %>/partials/cancel"'
    assert_includes changes_panel_erb, 'id="buffer-recovery"'
    assert_includes changes_panel_erb, 'hx-trigger="rubik:refresh-buffer-recovery from:document, buffer_updated from:document"'
    assert_includes review_pane_erb, 'hx-trigger="load, every 3s, rubik:refresh-status from:document"'
    assert_includes review_pane_erb, 'hx-sync="this:replace"'
    buffer_recovery_tag = changes_panel_erb[/<div id="buffer-recovery".*?hx-trigger="[^"]+">/m]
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

    subagent_detail_tag = review_pane_erb[/<div id="subagent-detail".*?hx-trigger="[^"]+">/m]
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

    assert_includes sidebar_erb, 'hx-trigger="input changed delay:200ms, search"'
    assert_includes sidebar_erb, 'id="btn-new-session"'
    assert_includes sidebar_erb, 'hx-post="/sessions/<%= h(session_id) %>/partials/sessions/new"'
    assert_includes review_pane_erb, 'hx-get="/sessions/<%= h(session_id) %>/partials/subagents"'
    assert_includes changes_panel_erb, 'hx-post="/sessions/<%= h(session_id) %>/partials/quality_actions"'
    assert_includes stream_pane_erb, 'hx-get="/sessions/<%= h(session_id) %>/partials/goal"'
    assert_includes changes_panel_erb, 'hx-get="/sessions/<%= h(session_id) %>/partials/buffer"'

    pane_js = File.read(File.expand_path("../public/js/pane.js", __dir__))
    refute_includes pane_js, "subagentPollTimer"
    refute_includes pane_js, "setInterval"
  end

  def test_index_and_partials_stay_within_line_guideline
    views_root = File.expand_path("../views", __dir__)
    templates = [File.join(views_root, "index.erb")] + Dir.glob(File.join(views_root, "partials", "*.erb"))

    templates.each do |path|
      lines = File.readlines(path).length
      assert_operator lines, :<=, 300, "#{File.basename(path)} exceeds the 300-line guideline (#{lines} lines)"
    end
  end

  # Issue #94: switching away from a conversation with running work must warn
  # truthfully about parked background execution and staged changes, and idle
  # conversations must keep the existing two-click staged-changes confirm.
  def test_switch_confirm_tracks_running_work_with_truthful_copy
    public_root = File.expand_path("../public/js", __dir__)
    views_root = File.expand_path("../views", __dir__)

    context_js = File.read(File.join(public_root, "context.js"))
    assert_includes context_js, "runningSubagents: 0,"
    assert_includes context_js, "runningTasks: 0,"
    assert_equal 2, context_js.scan("pendingApprovals: new Map(),").length

    lifecycle_js = File.read(File.join(public_root, "htmx_lifecycle.js"))
    assert_includes lifecycle_js, "state.runningTasks = Number.isFinite(running) && running > 0 ? running : 0;"
    assert_includes lifecycle_js, "state.runningSubagents = Number.isFinite(running) && running > 0 ? running : 0;"

    approvals_js = File.read(File.join(public_root, "approvals.js"))
    assert_includes approvals_js, "export function setPendingApprovals(sessionId, approvals)"
    assert_includes approvals_js, "export function trackApprovalEvent(eventName, data)"
    assert_includes approvals_js, "state.pendingApprovals.set(key, ids);"
    assert_includes approvals_js, 'eventName === "approval_requested"'
    assert_includes approvals_js, 'eventName === "approval_resolved"'

    events_js = File.read(File.join(public_root, "events.js"))
    assert_includes events_js, "setPendingApprovals(activeSessionId, pending);"
    assert_includes events_js, "trackApprovalEvent(eventName, data);"
    assert_operator events_js.index("trackApprovalEvent(eventName, data);"),
                    :<, events_js.index("if (!isActiveSessionEvent(data)) return;")

    sessions_js = File.read(File.join(public_root, "sessions.js"))
    assert_includes sessions_js, "state.runningSubagents > 0 || state.runningTasks > 0 || Boolean(pending && pending.size > 0)"
    assert_includes sessions_js, "setPendingApprovals(activeSessionId, pending);"
    assert_includes sessions_js, "export function resetNewSessionConfirm()"
    assert_includes sessions_js, "export function resetDirtyNewSessionConfirm()"
    assert_includes sessions_js, 'btn.dataset.confirmKind = "dirty";'
    assert_includes sessions_js, 'btn.dataset.confirmKind = "running";'
    assert_includes sessions_js, "delete btn.dataset.confirmKind;"
    assert_includes sessions_js, 'armRunningWorkConfirm(src, "Leave running & start new");'
    assert_includes sessions_js, 'armRunningWorkConfirm(src, "Park & switch");'
    assert_includes sessions_js, '"Leave running & start new?"'
    assert_includes sessions_js, '"Park & switch?"'
    assert_includes sessions_js, 'src.dataset.confirmSwitch === "true"'
    assert_includes sessions_js, 'showToast(PARKED_WORK_WARNING, "warning");'
    assert_includes sessions_js, "announceConfirmation(`Activate ${actionLabel} again to switch.`);"
    refute_includes sessions_js, "will be discarded"
    refute_includes sessions_js, "Discard changes & start new?"
    assert_includes sessions_js, "Staged changes stay with this conversation. Activate New conversation again to start a new conversation."

    buffer_js = File.read(File.join(public_root, "buffer.js"))
    assert_includes buffer_js, "resetDirtyNewSessionConfirm();"

    parked_copy = sessions_js[/const PARKED_WORK_WARNING =(.*?)\n\n/m, 1]
    refute_nil parked_copy
    [
      "keep running in the background, out of sight",
      "16-session eviction limit",
      "only idle ones are evicted",
      "deleting this conversation cancels its parked work",
      "Staged changes stay with this conversation."
    ].each { |phrase| assert_includes parked_copy, phrase }
    refute_includes parked_copy, "deleting this conversation stops its work"

    transcript_js = File.read(File.join(public_root, "transcript.js"))
    assert_includes transcript_js, "state.approvalCards.clear();"
    refute_includes transcript_js, "state.pendingApprovals.clear();"

    history_erb = File.read(File.join(views_root, "partials", "_history.erb"))
    resume_tag = history_erb.lines.drop_while { |line| !line.include?("class=\"btn btn-ghost btn-xs history-resume\"") }
                            .take_while { |line| !line.include?("Resume</button>") }.join
    refute_empty resume_tag
    assert_includes resume_tag, 'data-confirm-switch="true"'
    assert_includes resume_tag, 'data-conversation-label="<%= h(entry[:label]) %>"'
    assert_includes resume_tag, 'hx-post="/sessions/<%= h(session_id) %>/partials/history/<%= h(entry[:id]) %>/<%= h(entry[:resume_action]) %>"'
    assert_includes resume_tag, 'hx-swap="none"'
    csp_surface = [sessions_js, context_js, lifecycle_js, approvals_js, events_js, buffer_js, transcript_js, history_erb].join("\n")
    refute_match(/\bhx-confirm\b|\bhx-on:|<script|<style/i, csp_surface)
  end
end
