// Boot: wire feature bindings, then hydrate the workspace.
// Loaded by /app.js (type=module); vendored UMD globals (marked,
// hljs, Diff2Html, htmx) are classic scripts that run before modules.

import { appEl, els, state, refreshEls, resetWorkspaceState } from "./context.js";
import { readStoredTheme, applyTheme, bindTheme } from "./theme.js";
import { restoreSidebarPreference, bindSidebar, closeMobileSidebar } from "./sidebar.js";
import { setGreeting, updateSendState, bindTimeline } from "./timeline.js";
import { bindComposer, resetComposerState } from "./composer.js";
import { bindGoalMode, refreshGoalStatus, syncGoalModeAvailability } from "./goal.js";
import { refreshBuffer, bindBuffer, hideConflicts, resetDiscardAllConfirm } from "./buffer.js";
import { bindQualityActions, resetQualityFailureDedup } from "./quality_actions.js";
import { bindPane, setDiffPaneOpen } from "./pane.js";
import { bindPalette, isPaletteOpen, openPalette, closePalette } from "./palette.js";
import { hydrateActiveSession, bindSessions, resetConfirmTimers } from "./sessions.js";
import { bindEvents, disconnectEvents, resetEventBridgeState } from "./events.js";
import { resetSubagentUiState } from "./subagents.js";
import { bindHtmxLifecycle, registerSwapHandler } from "./htmx_lifecycle.js";
import { bindApprovals } from "./approvals.js";

export { registerSwapHandler } from "./htmx_lifecycle.js";

function bindGlobalKeys() {
  if (bindGlobalKeys._bound) return;
  bindGlobalKeys._bound = true;
  document.addEventListener("keydown", (ev) => {
    if ((ev.ctrlKey || ev.metaKey) && ev.key.toLowerCase() === "k") {
      ev.preventDefault();
      if (isPaletteOpen()) closePalette();
      else openPalette();
      return;
    }

    if (ev.key === "/" && !isPaletteOpen() && !ev.ctrlKey && !ev.metaKey && !ev.altKey) {
      const target = ev.target;
      const tag = target && target.tagName ? target.tagName.toLowerCase() : "";
      if (tag !== "input" && tag !== "textarea" && tag !== "select" && !(target && target.isContentEditable)) {
        ev.preventDefault();
        if (els.promptInput) els.promptInput.focus();
        return;
      }
    }

    if (ev.key !== "Escape") return;
    if (isPaletteOpen()) {
      closePalette();
      ev.preventDefault();
      return;
    }
    if (els.btnStop && !els.btnStop.classList.contains("hidden") && !els.btnStop.disabled) {
      ev.preventDefault();
      els.btnStop.click();
      return;
    }

    if (appEl && appEl.classList.contains("sidebar-open")) {
      closeMobileSidebar();
      if (els.btnMenu) els.btnMenu.focus();
      ev.preventDefault();
      return;
    }

    if (window.innerWidth <= 1024 && appEl && !appEl.classList.contains("diff-collapsed")) {
      setDiffPaneOpen(false);
      let toggleEl = els.btnToggleDiff;
      if (state.paneTab === "subagents") toggleEl = els.btnToggleSubagents;
      else if (state.paneTab === "tasks" || state.paneTab === "diagnostics") toggleEl = els.btnToggleStatus;
      if (toggleEl) toggleEl.focus();
      ev.preventDefault();
      return;
    }

    let dismissed = false;
    const conflictBanner = document.querySelector("#conflict-banner .conflict-banner");
    if (conflictBanner && !conflictBanner.classList.contains("hidden")) {
      hideConflicts();
      dismissed = true;
    }
    const errorNotices = els.timeline ? els.timeline.querySelectorAll(".notice-error") : [];
    if (errorNotices.length > 0) {
      errorNotices.forEach((el) => el.remove());
      dismissed = true;
    }
    if (dismissed) ev.preventDefault();
  });
}

function teardownWorkspace() {
  resetConfirmTimers();
  resetDiscardAllConfirm();
  resetQualityFailureDedup();
  resetComposerState();
  resetEventBridgeState();
  resetSubagentUiState();
  resetWorkspaceState();
}

function initWorkspace({ hydrate = true } = {}) {
  refreshEls();
  if (!appEl) return;
  appEl.dataset.rubikBooted = "true";

  bindTheme();
  bindSidebar();
  bindTimeline();
  bindComposer();
  bindGoalMode();
  bindSessions();
  bindPane();
  bindBuffer();
  bindQualityActions();
  bindPalette();
  bindApprovals();
  bindEvents();

  applyTheme(readStoredTheme());
  restoreSidebarPreference();
  setGreeting();
  updateSendState();
  if (hydrate) {
    hydrateActiveSession();
    refreshBuffer();
    refreshGoalStatus();
  }
  if (els.promptInput && window.innerWidth > 640) els.promptInput.focus();
}

if (appEl && appEl.dataset.rubikBooted !== "true") {
  bindHtmxLifecycle();
  bindGlobalKeys();
  window.addEventListener("beforeunload", disconnectEvents);
  // pagehide is the reliable unload signal on mobile/bfcache (beforeunload
  // is often skipped); disconnectEvents is idempotent, so firing twice is safe.
  window.addEventListener("pagehide", disconnectEvents);

  registerSwapHandler((target) => {
    if (target && target.id === "buffer-recovery") {
      syncGoalModeAvailability();
      return undefined;
    }
    if (!target || target.id !== "app") return undefined;
    initWorkspace({ hydrate: true });
    return teardownWorkspace;
  });

  // Bind SSE event listeners before hx-sse:connect fires load on #sse-bridge.
  initWorkspace({ hydrate: true });
}
