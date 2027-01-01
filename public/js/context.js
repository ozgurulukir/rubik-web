// Shared page context: DOM refs, session identity, and UI state.
// Module scripts are deferred, so the DOM is fully parsed by the
// time this runs (the script tag sits at the end of <body>).

export let appEl = document.getElementById("app");

export function getActiveSessionId() {
  const el = document.getElementById("app");
  return el && el.dataset ? (el.dataset.sessionId || "") : "";
}

export function getActiveWorkspaceId() {
  const el = document.getElementById("app");
  return el && el.dataset ? (el.dataset.workspaceId || "") : "";
}

export function getCsrfToken() {
  const meta = document.querySelector('meta[name="csrf-token"]');
  return meta ? (meta.getAttribute("content") || "") : "";
}

function queryEls() {
  return {
    sidebarBackdrop: document.getElementById("sidebar-backdrop"),
    btnMenu: document.getElementById("btn-menu"),
    btnCollapseSidebar: document.getElementById("btn-collapse-sidebar"),
    btnNewSession: document.getElementById("btn-new-session"),
    conversationTitle: document.getElementById("conversation-title"),
    sseStatus: document.getElementById("sse-status"),
    sseBridge: document.getElementById("sse-bridge"),
    dirtyCount: document.getElementById("dirty-count"),
    dirtyList: document.getElementById("dirty-files-list"),
    diffFileCount: document.getElementById("diff-file-count"),
    diffToggleCount: document.getElementById("diff-toggle-count"),
    diffFilesStrip: document.getElementById("diff-files-strip"),
    timeline: document.getElementById("timeline"),
    btnScrollBottom: document.getElementById("btn-scroll-bottom"),
    composerForm: document.getElementById("composer-form"),
    composerPlanOnly: document.getElementById("composer-plan-only"),
    composerGoalMode: document.getElementById("composer-goal-mode"),
    promptInput: document.getElementById("prompt-input"),
    btnPlanMode: document.getElementById("btn-plan-mode"),
    btnGoalMode: document.getElementById("btn-goal-mode"),
    goalBanner: document.getElementById("goal-banner"),
    goalBannerTitle: document.getElementById("goal-banner-title"),
    goalBannerDetail: document.getElementById("goal-banner-detail"),
    goalBannerProgress: document.getElementById("goal-banner-progress"),
    btnGoalCancel: document.getElementById("btn-goal-cancel"),
    composerHint: document.getElementById("composer-hint"),
    btnSend: document.getElementById("btn-send"),
    btnStop: document.getElementById("btn-stop"),
    btnToggleDiff: document.getElementById("btn-toggle-diff"),
    btnCloseDiff: document.getElementById("btn-close-diff"),
    btnUnified: document.getElementById("btn-diff-unified"),
    btnSbs: document.getElementById("btn-diff-sbs"),
    btnApplyAll: document.getElementById("btn-apply-all"),
    btnDiscardAll: document.getElementById("btn-discard-all"),
    conflictBanner: document.getElementById("conflict-banner"),
    conflictList: document.getElementById("conflict-list"),
    btnForceApply: document.getElementById("btn-force-apply"),
    btnCancelConflict: document.getElementById("btn-cancel-conflict"),
    diffViewer: document.getElementById("diff-viewer"),
    activeModel: document.getElementById("active-model"),
    streamSubtitleModel: document.getElementById("stream-subtitle-model"),
    modelSelect: document.getElementById("model-select"),
    modelSelectLabel: document.getElementById("model-select-label"),
    modelMenu: document.getElementById("model-menu"),
    historyList: document.getElementById("session-history-list"),
    btnToggleStatus: document.getElementById("btn-toggle-status"),
    btnToggleSubagents: document.getElementById("btn-toggle-subagents"),
    subagentsToggleCount: document.getElementById("subagents-toggle-count"),
    tabChanges: document.getElementById("tab-changes"),
    tabSubagents: document.getElementById("tab-subagents"),
    changesPanel: document.getElementById("changes-panel"),
    subagentsPanel: document.getElementById("subagents-panel"),
    diffViewControls: document.getElementById("diff-view-controls"),
    subagentsTabCount: document.getElementById("subagents-tab-count"),
    subagentsTabs: document.getElementById("subagent-tabs"),
    subagentDetail: document.getElementById("subagent-detail"),
    subagentsLiveSummary: document.getElementById("subagents-live-summary"),
    btnRefreshSubagents: document.getElementById("btn-refresh-subagents"),
    tabTasks: document.getElementById("tab-tasks"),
    tabDiagnostics: document.getElementById("tab-diagnostics"),
    tasksPanel: document.getElementById("tasks-panel"),
    diagnosticsPanel: document.getElementById("diagnostics-panel"),
    btnThemeToggle: document.getElementById("btn-theme-toggle"),
    toastContainer: document.getElementById("toast-container"),
    historySearch: document.getElementById("history-search"),
    stagedGroup: document.getElementById("sidebar-staged-group"),
    diffStats: document.getElementById("diff-stats"),
    emptyGreeting: document.getElementById("empty-greeting"),
    btnOpenPalette: document.getElementById("btn-open-palette"),
    palette: document.getElementById("command-palette"),
    paletteInput: document.getElementById("palette-input"),
    paletteList: document.getElementById("palette-list"),
    btnQualityTest: document.getElementById("btn-quality-test"),
    btnQualityLint: document.getElementById("btn-quality-lint"),
    btnQualityFormat: document.getElementById("btn-quality-format"),
    qualityStatus: document.getElementById("quality-status"),
    qualityOutput: document.getElementById("quality-output"),
    historyResults: document.getElementById("history-results-live"),
    confirmLiveRegion: document.getElementById("confirm-live-region")
  };
}

export const els = queryEls();

export function refreshEls() {
  appEl = document.getElementById("app");
  Object.assign(els, queryEls());
  return els;
}

export const state = {
  diffFormat: "line-by-line",
  lastDiff: "",
  dirtyFiles: [],
  subagents: [],
  liveSubagents: [],
  selectedSubagentId: null,
  paneTab: "changes",
  subagentAutoOpenPending: false,
  currentAssistantEl: null,
  currentAssistantText: "",
  toolCards: new Map(),
  runningTools: [],
  approvalCards: new Map(),
  resolvedApprovalCards: new Set(),
  pendingApprovals: new Map(),
  runningSubagents: 0,
  runningTasks: 0,
  busy: false,
  planOnly: false,
  goalMode: false,
  goalActive: false,
  goalProgress: null,
  stickToBottom: true,
  hasCustomTitle: false,
  allSessions: [],
  historyQuery: "",
  viewingSessionId: null,
  paletteItems: [],
  paletteIndex: 0,
  paletteReturnFocus: null,
  thinkingEl: null,
  diffAutoOpenPending: false,
  streamRafId: null,
  streamTimerId: null,
  streamLastRenderAt: 0,
  streamChunkSeq: 0,
  hydrateRequestId: 0,
  lastDiffFormat: null,
  sseDisconnected: false,
  historySearchTimer: null,
  transcriptLoadingEl: null,
  transcriptRequestId: 0,
  bufferEtag: null,
  bufferRequestSeq: 0,
  bufferAbort: null,
  reconnectSyncSeq: 0,
  turnEventSeq: 0,
  qualityOutput: "",
  qualityRunning: false
};

export function resetWorkspaceState() {
  if (state.streamRafId !== null && typeof window.cancelAnimationFrame === "function") {
    window.cancelAnimationFrame(state.streamRafId);
  }
  if (state.streamTimerId !== null) window.clearTimeout(state.streamTimerId);
  if (state.bufferAbort) state.bufferAbort.abort();
  if (state.historySearchTimer !== null) window.clearTimeout(state.historySearchTimer);

  Object.assign(state, {
    lastDiff: "",
    dirtyFiles: [],
    subagents: [],
    liveSubagents: [],
    selectedSubagentId: null,
    paneTab: "changes",
    subagentAutoOpenPending: false,
    currentAssistantEl: null,
    currentAssistantText: "",
    toolCards: new Map(),
    runningTools: [],
    approvalCards: new Map(),
    resolvedApprovalCards: new Set(),
    pendingApprovals: new Map(),
    runningSubagents: 0,
    runningTasks: 0,
    busy: false,
    planOnly: false,
    goalMode: false,
    goalActive: false,
    goalProgress: null,
    stickToBottom: true,
    hasCustomTitle: false,
    allSessions: [],
    viewingSessionId: null,
    thinkingEl: null,
    diffAutoOpenPending: false,
    streamRafId: null,
    streamTimerId: null,
    streamLastRenderAt: 0,
    streamChunkSeq: 0,
    hydrateRequestId: state.hydrateRequestId + 1,
    lastDiffFormat: null,
    sseDisconnected: false,
    historySearchTimer: null,
    transcriptLoadingEl: null,
    transcriptRequestId: state.transcriptRequestId + 1,
    bufferEtag: null,
    bufferRequestSeq: state.bufferRequestSeq + 1,
    bufferAbort: null,
    reconnectSyncSeq: state.reconnectSyncSeq + 1,
    turnEventSeq: 0,
    qualityOutput: "",
    qualityRunning: false
  });
}

export const emptyHeroTemplate = document.querySelector(".empty-hero");

export const DEFAULT_COMPOSER_HINT = els.composerHint ? els.composerHint.textContent : "";
