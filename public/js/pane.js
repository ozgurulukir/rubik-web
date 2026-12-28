// Right review pane: Changes/Subagents tabs and polling.

import { appEl, els, state } from "./context.js";
import { refreshSubagents, renderSubagents } from "./subagents.js";

export function isPaneOpen() {
  return !appEl.classList.contains("diff-collapsed");
}

export function syncPaneToggles() {
  const open = isPaneOpen();
  if (els.btnToggleDiff) {
    els.btnToggleDiff.setAttribute("aria-expanded", String(open && state.paneTab === "changes"));
  }
  if (els.btnToggleSubagents) {
    els.btnToggleSubagents.setAttribute("aria-expanded", String(open && state.paneTab === "subagents"));
  }
}

export function setDiffPaneOpen(open) {
  appEl.classList.toggle("diff-collapsed", !open);
  syncPaneToggles();
  if (!open) stopSubagentPolling();
  if (open && state.paneTab === "subagents") startSubagentPolling();
}

export function setPaneTab(tab) {
  state.paneTab = tab === "subagents" ? "subagents" : "changes";
  const isSubagents = state.paneTab === "subagents";
  if (els.tabChanges) {
    els.tabChanges.classList.toggle("active", !isSubagents);
    els.tabChanges.setAttribute("aria-selected", String(!isSubagents));
    els.tabChanges.tabIndex = !isSubagents ? 0 : -1;
  }
  if (els.tabSubagents) {
    els.tabSubagents.classList.toggle("active", isSubagents);
    els.tabSubagents.setAttribute("aria-selected", String(isSubagents));
    els.tabSubagents.tabIndex = isSubagents ? 0 : -1;
  }
  if (els.changesPanel) els.changesPanel.classList.toggle("hidden", isSubagents);
  if (els.subagentsPanel) els.subagentsPanel.classList.toggle("hidden", !isSubagents);
  if (els.diffViewControls) els.diffViewControls.classList.toggle("hidden", isSubagents);
  syncPaneToggles();
  if (isSubagents && isPaneOpen()) {
    refreshSubagents();
    startSubagentPolling();
  } else {
    stopSubagentPolling();
  }
}

export function openPaneTab(tab) {
  setPaneTab(tab);
  setDiffPaneOpen(true);
}

export function toggleSubagentsPane() {
  if (isPaneOpen() && state.paneTab === "subagents") {
    setDiffPaneOpen(false);
  } else {
    openPaneTab("subagents");
  }
}

export function startSubagentPolling() {
  if (state.subagentPollTimer) return;
  state.subagentPollTimer = window.setInterval(() => { refreshSubagents(); }, 3000);
}

export function stopSubagentPolling() {
  if (state.subagentPollTimer) {
    window.clearInterval(state.subagentPollTimer);
    state.subagentPollTimer = null;
  }
}

export function bindPane() {
  if (els.btnToggleDiff) {
    els.btnToggleDiff.addEventListener("click", () => {
      if (!isPaneOpen()) {
        openPaneTab("changes");
      } else if (state.paneTab !== "changes") {
        setPaneTab("changes");
      } else {
        setDiffPaneOpen(false);
      }
    });
  }
  if (els.btnToggleSubagents) {
    els.btnToggleSubagents.addEventListener("click", toggleSubagentsPane);
  }
  if (els.btnCloseDiff) {
    els.btnCloseDiff.addEventListener("click", () => setDiffPaneOpen(false));
  }
  if (els.tabChanges) {
    els.tabChanges.addEventListener("click", () => setPaneTab("changes"));
  }
  if (els.tabSubagents) {
    els.tabSubagents.addEventListener("click", () => setPaneTab("subagents"));
  }
  const paneTabs = [els.tabChanges, els.tabSubagents].filter(Boolean);
  paneTabs.forEach((tabEl) => {
    tabEl.addEventListener("keydown", (ev) => {
      if (ev.key !== "ArrowRight" && ev.key !== "ArrowLeft") return;
      ev.preventDefault();
      const step = ev.key === "ArrowRight" ? 1 : -1;
      const nextEl = paneTabs[(paneTabs.indexOf(tabEl) + step + paneTabs.length) % paneTabs.length];
      if (!nextEl) return;
      setPaneTab(nextEl === els.tabSubagents ? "subagents" : "changes");
      nextEl.focus();
    });
  });
  if (els.subagentsTabs) {
    els.subagentsTabs.addEventListener("click", (ev) => {
      const btn = ev.target.closest("[data-subagent-id]");
      if (!btn) return;
      state.selectedSubagentId = btn.dataset.subagentId;
      renderSubagents();
    });
  }
  if (els.btnRefreshSubagents) {
    els.btnRefreshSubagents.addEventListener("click", () => refreshSubagents());
  }
}
