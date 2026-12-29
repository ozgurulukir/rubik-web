// Boot: wire feature bindings, then hydrate the workspace.
// Loaded by /app.js (type=module); vendored UMD globals (marked,
// hljs, Diff2Html) are classic scripts that run before modules.

import { appEl, els, state } from "./context.js";
import { readStoredTheme, applyTheme, bindTheme } from "./theme.js";
import { restoreSidebarPreference, bindSidebar, closeMobileSidebar } from "./sidebar.js";
import { setGreeting, updateSendState, bindTimeline } from "./timeline.js";
import { bindComposer, refreshModels } from "./composer.js";
import { bindGoalMode, refreshGoalStatus } from "./goal.js";
import { refreshBuffer, bindBuffer, hideConflicts } from "./buffer.js";
import { bindBufferRecovery } from "./buffer_recovery.js";
import { bindQualityActions } from "./quality_actions.js";
import { bindPane, setDiffPaneOpen } from "./pane.js";
import { bindPalette, isPaletteOpen, openPalette, closePalette } from "./palette.js";
import { hydrateActiveSession, refreshHistory, bindSessions } from "./sessions.js";
import { refreshSubagents } from "./subagents.js";
import { refreshStatusPanels } from "./diagnostics.js";
import { connectEvents, disconnectEvents } from "./events.js";

let mainBootstrapped = false;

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

    if (appEl.classList.contains("sidebar-open")) {
      closeMobileSidebar();
      if (els.btnMenu) els.btnMenu.focus();
      ev.preventDefault();
      return;
    }

    if (window.innerWidth <= 1024 && !appEl.classList.contains("diff-collapsed")) {
      setDiffPaneOpen(false);
      let toggleEl = els.btnToggleDiff;
      if (state.paneTab === "subagents") toggleEl = els.btnToggleSubagents;
      else if (state.paneTab === "tasks" || state.paneTab === "diagnostics") toggleEl = els.btnToggleStatus;
      if (toggleEl) toggleEl.focus();
      ev.preventDefault();
      return;
    }

    let dismissed = false;
    if (els.conflictBanner && !els.conflictBanner.classList.contains("hidden")) {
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

if (appEl && !mainBootstrapped) {
  mainBootstrapped = true;
  bindTheme();
  bindSidebar();
  bindTimeline();
  bindComposer();
  bindGoalMode();
  bindSessions();
  bindPane();
  bindBuffer();
  bindBufferRecovery();
  bindQualityActions();
  bindPalette();
  bindGlobalKeys();

  window.addEventListener("beforeunload", disconnectEvents);

  applyTheme(readStoredTheme());
  restoreSidebarPreference();
  setGreeting();
  // connectEvents closes any existing source first; disconnect here too
  // so a duplicate boot can never leave two EventSources feeding chunks.
  disconnectEvents();
  connectEvents();
  hydrateActiveSession();
  refreshBuffer();
  refreshModels();
  refreshHistory();
  refreshSubagents();
  refreshStatusPanels();
  refreshGoalStatus();
  updateSendState();
  if (els.promptInput && window.innerWidth > 640) els.promptInput.focus();
}
