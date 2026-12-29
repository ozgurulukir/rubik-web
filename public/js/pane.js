// Right review pane: Changes/Subagents/Tasks/Diagnostics tabs and polling.

import { appEl, els, state } from "./context.js";
import { refreshSubagents, renderSubagents } from "./subagents.js";
import { refreshStatusPanels } from "./diagnostics.js";

const STATUS_POLL_INTERVAL_MS = 3000;

const TABS = [
  { id: "changes", button: "tabChanges", panel: "changesPanel" },
  { id: "subagents", button: "tabSubagents", panel: "subagentsPanel" },
  { id: "tasks", button: "tabTasks", panel: "tasksPanel" },
  { id: "diagnostics", button: "tabDiagnostics", panel: "diagnosticsPanel" }
];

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
  if (els.btnToggleStatus) {
    els.btnToggleStatus.setAttribute("aria-expanded", String(open && (state.paneTab === "tasks" || state.paneTab === "diagnostics")));
  }
}

export function setDiffPaneOpen(open, refresh = true) {
  appEl.classList.toggle("diff-collapsed", !open);
  syncPaneToggles();
  if (!open) {
    stopSubagentPolling();
    stopStatusPolling();
    return;
  }
  if (refresh) startPollingForActiveTab();
}

function startPollingForActiveTab() {
  if (state.paneTab === "subagents") {
    refreshSubagents();
    startSubagentPolling();
  } else if (state.paneTab === "tasks" || state.paneTab === "diagnostics") {
    refreshStatusPanels();
    startStatusPolling();
  }
}

export function setPaneTab(tab) {
  const active = TABS.some((entry) => entry.id === tab) ? tab : "changes";
  state.paneTab = active;
  TABS.forEach((entry) => {
    const isActive = entry.id === active;
    const tabEl = els[entry.button];
    if (tabEl) {
      tabEl.classList.toggle("active", isActive);
      tabEl.setAttribute("aria-selected", String(isActive));
      tabEl.tabIndex = isActive ? 0 : -1;
    }
    const panelEl = els[entry.panel];
    if (panelEl) panelEl.classList.toggle("hidden", !isActive);
  });
  if (els.diffViewControls) els.diffViewControls.classList.toggle("hidden", active !== "changes");
  syncPaneToggles();
  stopSubagentPolling();
  stopStatusPolling();
  if (isPaneOpen()) startPollingForActiveTab();
}

export function openPaneTab(tab) {
  setDiffPaneOpen(true, false);
  setPaneTab(tab);
}

export function toggleSubagentsPane() {
  if (isPaneOpen() && state.paneTab === "subagents") {
    setDiffPaneOpen(false);
  } else {
    openPaneTab("subagents");
  }
}

export function toggleStatusPane() {
  if (isPaneOpen() && (state.paneTab === "tasks" || state.paneTab === "diagnostics")) {
    setDiffPaneOpen(false);
  } else {
    openPaneTab("tasks");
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

export function startStatusPolling() {
  if (state.statusPollTimer) return;
  state.statusPollTimer = window.setInterval(() => { refreshStatusPanels(); }, STATUS_POLL_INTERVAL_MS);
}

export function stopStatusPolling() {
  if (state.statusPollTimer) {
    window.clearInterval(state.statusPollTimer);
    state.statusPollTimer = null;
  }
}

export function bindPane() {
  if (bindPane._bound) return;
  bindPane._bound = true;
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
  if (els.btnToggleStatus) {
    els.btnToggleStatus.addEventListener("click", toggleStatusPane);
  }
  if (els.btnCloseDiff) {
    els.btnCloseDiff.addEventListener("click", () => setDiffPaneOpen(false));
  }
  TABS.forEach((entry) => {
    const tabEl = els[entry.button];
    if (tabEl) tabEl.addEventListener("click", () => setPaneTab(entry.id));
  });
  const paneTabs = TABS.map((entry) => els[entry.button]).filter(Boolean);
  paneTabs.forEach((tabEl) => {
    tabEl.addEventListener("keydown", (ev) => {
      if (ev.key !== "ArrowRight" && ev.key !== "ArrowLeft") return;
      ev.preventDefault();
      const step = ev.key === "ArrowRight" ? 1 : -1;
      const nextEl = paneTabs[(paneTabs.indexOf(tabEl) + step + paneTabs.length) % paneTabs.length];
      if (!nextEl) return;
      const target = TABS.find((entry) => els[entry.button] === nextEl);
      if (target) setPaneTab(target.id);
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
  if (els.btnRefreshTasks) {
    els.btnRefreshTasks.addEventListener("click", () => refreshStatusPanels());
  }
  if (els.btnRefreshDmesg) {
    els.btnRefreshDmesg.addEventListener("click", () => refreshStatusPanels());
  }
}
