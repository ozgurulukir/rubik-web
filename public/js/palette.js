// Command palette (quick actions).

import { appEl, els, state, getActiveSessionId } from "./context.js";
import { createNewSession, refreshHistory } from "./sessions.js";
import { openPaneTab, setDiffPaneOpen, toggleSubagentsPane } from "./pane.js";
import { toggleTheme } from "./theme.js";
import { toggleSidebar } from "./sidebar.js";
import { refreshBuffer } from "./buffer.js";
import { runQualityAction } from "./quality_actions.js";
import { setGoalMode, cancelGoalRun } from "./goal.js";
import { showToast } from "./toast.js";

function triggerUndoBuffer() {
  if (!window.htmx || typeof window.htmx.ajax !== "function") return;
  const btn = document.querySelector("#btn-buffer-undo");
  if (!btn || btn.disabled) {
    if (btn && !btn.classList.contains("htmx-request")) {
      showToast(state.busy ? "Wait for the current reply to finish first" : "No snapshots to undo", "warning");
    }
    return;
  }
  const activeSessionId = encodeURIComponent(getActiveSessionId());
  window.htmx.ajax("POST", `/sessions/${activeSessionId}/partials/buffer_recovery/undo`, {
    source: btn,
    target: "#buffer-recovery",
    swap: "innerHTML"
  });
}

export function paletteActions() {
  return [
    { label: "New conversation", hint: "Start fresh", run: () => createNewSession() },
    { label: "Toggle changes panel", hint: "Review edits", run: () => setDiffPaneOpen(appEl.classList.contains("diff-collapsed")) },
    { label: "Toggle subagents panel", hint: "Follow delegated work", run: () => toggleSubagentsPane() },
    { label: "Inspect tasks", hint: "Background processes", run: () => openPaneTab("tasks") },
    { label: "Inspect diagnostics", hint: "Recent kernel log", run: () => openPaneTab("diagnostics") },
    { label: "Toggle theme", hint: "Light / dark", run: () => toggleTheme() },
    { label: "Toggle sidebar", hint: "Show / hide", run: () => toggleSidebar() },
    { label: "Focus composer", hint: "Write a message", run: () => { els.promptInput.focus(); } },
    {
      label: "Search conversations",
      hint: "Filter history",
      run: () => {
        if (window.innerWidth <= 1024) {
          appEl.classList.add("sidebar-open");
          if (els.btnMenu) els.btnMenu.setAttribute("aria-expanded", "true");
        }
        if (els.historySearch) {
          const scroller = els.historySearch.closest(".sidebar-scroll");
          if (scroller) scroller.scrollTop = 0;
          els.historySearch.focus({ preventScroll: true });
        }
      }
    },
    { label: "Refresh conversations", hint: "Reload list", run: () => refreshHistory() },
    { label: "Refresh changes", hint: "Reload diffs", run: () => refreshBuffer() },
    { label: "Undo buffer snapshot", hint: "Revert last edit", run: () => triggerUndoBuffer() },
    { label: "Run tests", hint: "Allowlisted suite", run: () => runQualityAction("test") },
    { label: "Lint staged files", hint: "Syntax check", run: () => runQualityAction("lint") },
    { label: "Format staged Ruby files", hint: "In-memory autocorrect", run: () => runQualityAction("format") },
    { label: "Start goal run", hint: "Autonomous multi-step mode", run: () => { if (setGoalMode(true) && els.promptInput) els.promptInput.focus(); } },
    { label: "Cancel active goal", hint: "Stop autonomous run", run: () => cancelGoalRun() }
  ];
}

function focusPaletteInput() {
  // Exactly one focus call per open: skip if the input already holds focus
  // (e.g. a redundant openPalette call on an already-open palette).
  if (document.activeElement === els.paletteInput) return;
  els.paletteInput.focus();
}

export function isPaletteOpen() {
  return els.palette && !els.palette.classList.contains("hidden");
}

export function renderPalette() {
  if (!els.paletteList || !els.paletteInput) return;
  const query = els.paletteInput.value.trim().toLowerCase();
  const all = paletteActions();
  state.paletteItems = query ? all.filter((item) => item.label.toLowerCase().includes(query)) : all;
  state.paletteIndex = Math.min(state.paletteIndex, Math.max(0, state.paletteItems.length - 1));
  els.paletteList.innerHTML = "";
  if (state.paletteItems.length === 0) {
    const li = document.createElement("li");
    li.className = "palette-empty";
    li.setAttribute("role", "presentation");
    li.textContent = "No actions match your search";
    els.paletteList.appendChild(li);
    els.paletteInput.removeAttribute("aria-activedescendant");
    return;
  }
  state.paletteItems.forEach((item, idx) => {
    const li = document.createElement("li");
    li.setAttribute("role", "presentation");
    const btn = document.createElement("button");
    btn.type = "button";
    btn.id = `palette-option-${idx}`;
    btn.setAttribute("role", "option");
    btn.setAttribute("aria-selected", String(idx === state.paletteIndex));
    btn.className = `palette-item${idx === state.paletteIndex ? " is-active" : ""}`;
    btn.innerHTML = `<span></span><span class="palette-item-hint"></span>`;
    btn.children[0].textContent = item.label;
    btn.children[1].textContent = item.hint;
    btn.addEventListener("click", () => runPaletteItem(idx));
    btn.addEventListener("mouseenter", () => {
      state.paletteIndex = idx;
      renderPaletteActive();
    });
    li.appendChild(btn);
    els.paletteList.appendChild(li);
  });
  els.paletteInput.setAttribute("aria-activedescendant", `palette-option-${state.paletteIndex}`);
}

export function renderPaletteActive() {
  if (!els.paletteList) return;
  let activeId = null;
  els.paletteList.querySelectorAll(".palette-item").forEach((el, idx) => {
    const isActive = idx === state.paletteIndex;
    el.classList.toggle("is-active", isActive);
    el.setAttribute("aria-selected", String(isActive));
    if (isActive && el.id) activeId = el.id;
  });
  if (els.paletteInput) {
    if (activeId) {
      els.paletteInput.setAttribute("aria-activedescendant", activeId);
    } else {
      els.paletteInput.removeAttribute("aria-activedescendant");
    }
  }
}

export function runPaletteItem(idx) {
  const item = state.paletteItems[idx];
  closePalette();
  if (item) item.run();
}

export function openPalette() {
  if (!els.palette || !els.paletteInput) return;
  if (!isPaletteOpen()) state.paletteReturnFocus = document.activeElement;
  els.palette.classList.remove("hidden");
  els.paletteInput.setAttribute("aria-expanded", "true");
  els.paletteInput.value = "";
  state.paletteIndex = 0;
  renderPalette();
  focusPaletteInput();
}

export function closePalette() {
  if (els.palette) els.palette.classList.add("hidden");
  if (els.paletteInput) {
    els.paletteInput.setAttribute("aria-expanded", "false");
    els.paletteInput.removeAttribute("aria-activedescendant");
  }
  const returnFocus = state.paletteReturnFocus;
  state.paletteReturnFocus = null;
  if (returnFocus && document.contains(returnFocus) && typeof returnFocus.focus === "function") {
    returnFocus.focus();
  }
}

export function bindPalette() {
  if (els.btnOpenPalette && els.btnOpenPalette.dataset.rubikBound !== "true") {
    els.btnOpenPalette.dataset.rubikBound = "true";
    els.btnOpenPalette.addEventListener("click", openPalette);
  }
  if (bindPalette._bound) return;
  bindPalette._bound = true;
  if (els.palette) {
    els.palette.addEventListener("click", (ev) => {
      if (ev.target === els.palette) closePalette();
    });
    els.palette.addEventListener("keydown", (ev) => {
      if (ev.key !== "Tab") return;
      const focusable = Array.from(els.palette.querySelectorAll("button:not([disabled]), input:not([disabled])"));
      if (focusable.length === 0) return;
      const first = focusable[0];
      const last = focusable[focusable.length - 1];
      if (!els.palette.contains(document.activeElement)) {
        ev.preventDefault();
        first.focus();
      } else if (ev.shiftKey && document.activeElement === first) {
        ev.preventDefault();
        last.focus();
      } else if (!ev.shiftKey && document.activeElement === last) {
        ev.preventDefault();
        first.focus();
      }
    });
  }
  if (els.paletteInput) {
    els.paletteInput.addEventListener("input", () => {
      state.paletteIndex = 0;
      renderPalette();
    });
    els.paletteInput.addEventListener("keydown", (ev) => {
      const count = state.paletteItems.length;
      if (ev.key === "ArrowDown") {
        ev.preventDefault();
        if (count > 0) state.paletteIndex = (state.paletteIndex + 1) % count;
        renderPaletteActive();
      } else if (ev.key === "ArrowUp") {
        ev.preventDefault();
        if (count > 0) state.paletteIndex = (state.paletteIndex - 1 + count) % count;
        renderPaletteActive();
      } else if (ev.key === "Home") {
        ev.preventDefault();
        if (count > 0) state.paletteIndex = 0;
        renderPaletteActive();
      } else if (ev.key === "End") {
        ev.preventDefault();
        if (count > 0) state.paletteIndex = count - 1;
        renderPaletteActive();
      } else if (ev.key === "Enter") {
        ev.preventDefault();
        runPaletteItem(state.paletteIndex);
      }
    });
  }
}
