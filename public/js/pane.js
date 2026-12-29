// Right review pane: Changes/Subagents/Tasks/Diagnostics tabs (polling via htmx triggers).

import { appEl, els, state } from "./context.js";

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

function refreshActiveTab() {
  if (state.paneTab === "subagents") {
    document.dispatchEvent(new CustomEvent("rubik:refresh-subagents"));
  } else if (state.paneTab === "tasks" || state.paneTab === "diagnostics") {
    document.dispatchEvent(new CustomEvent("rubik:refresh-status"));
  }
}

export function setDiffPaneOpen(open, refresh = true) {
  appEl.classList.toggle("diff-collapsed", !open);
  syncPaneToggles();
  if (open && refresh) refreshActiveTab();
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
  if (isPaneOpen()) refreshActiveTab();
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

export function bindPane() {
  if (els.btnToggleDiff && els.btnToggleDiff.dataset.rubikBound !== "true") {
    els.btnToggleDiff.dataset.rubikBound = "true";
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
  if (els.btnToggleSubagents && els.btnToggleSubagents.dataset.rubikBound !== "true") {
    els.btnToggleSubagents.dataset.rubikBound = "true";
    els.btnToggleSubagents.addEventListener("click", toggleSubagentsPane);
  }
  if (els.btnToggleStatus && els.btnToggleStatus.dataset.rubikBound !== "true") {
    els.btnToggleStatus.dataset.rubikBound = "true";
    els.btnToggleStatus.addEventListener("click", toggleStatusPane);
  }
  if (els.btnCloseDiff && els.btnCloseDiff.dataset.rubikBound !== "true") {
    els.btnCloseDiff.dataset.rubikBound = "true";
    els.btnCloseDiff.addEventListener("click", () => setDiffPaneOpen(false));
  }
  TABS.forEach((entry) => {
    const tabEl = els[entry.button];
    if (!tabEl || tabEl.dataset.rubikBound === "true") return;
    tabEl.dataset.rubikBound = "true";
    tabEl.addEventListener("click", () => setPaneTab(entry.id));
  });
  const paneTabs = TABS.map((entry) => els[entry.button]).filter(Boolean);
  paneTabs.forEach((tabEl) => {
    if (tabEl.dataset.rubikKeyBound === "true") return;
    tabEl.dataset.rubikKeyBound = "true";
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
}
