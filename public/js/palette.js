// Command palette (quick actions).

import { appEl, els, state } from "./context.js";
import { createNewSession, refreshHistory } from "./sessions.js";
import { setDiffPaneOpen, toggleSubagentsPane } from "./pane.js";
import { toggleTheme } from "./theme.js";
import { toggleSidebar } from "./sidebar.js";
import { refreshBuffer } from "./buffer.js";

export function paletteActions() {
  return [
    { label: "New conversation", hint: "Start fresh", run: () => createNewSession() },
    { label: "Toggle changes panel", hint: "Review edits", run: () => setDiffPaneOpen(appEl.classList.contains("diff-collapsed")) },
    { label: "Toggle subagents panel", hint: "Follow delegated work", run: () => toggleSubagentsPane() },
    { label: "Toggle theme", hint: "Light / dark", run: () => toggleTheme() },
    { label: "Toggle sidebar", hint: "Show / hide", run: () => toggleSidebar() },
    { label: "Focus composer", hint: "Write a message", run: () => { els.promptInput.focus(); } },
    { label: "Search conversations", hint: "Filter history", run: () => { if (window.innerWidth <= 1024) { appEl.classList.add("sidebar-open"); if (els.btnMenu) els.btnMenu.setAttribute("aria-expanded", "true"); } if (els.historySearch) els.historySearch.focus(); } },
    { label: "Refresh conversations", hint: "Reload list", run: () => refreshHistory() },
    { label: "Refresh changes", hint: "Reload diffs", run: () => refreshBuffer() }
  ];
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
    li.textContent = "No actions match your search";
    els.paletteList.appendChild(li);
    return;
  }
  state.paletteItems.forEach((item, idx) => {
    const li = document.createElement("li");
    const btn = document.createElement("button");
    btn.type = "button";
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
}

export function renderPaletteActive() {
  if (!els.paletteList) return;
  els.paletteList.querySelectorAll(".palette-item").forEach((el, idx) => {
    el.classList.toggle("is-active", idx === state.paletteIndex);
  });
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
  els.paletteInput.value = "";
  state.paletteIndex = 0;
  renderPalette();
  els.paletteInput.focus();
}

export function closePalette() {
  if (els.palette) els.palette.classList.add("hidden");
  const returnFocus = state.paletteReturnFocus;
  state.paletteReturnFocus = null;
  if (returnFocus && document.contains(returnFocus) && typeof returnFocus.focus === "function") {
    returnFocus.focus();
  }
}

export function bindPalette() {
  if (els.btnOpenPalette) els.btnOpenPalette.addEventListener("click", openPalette);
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
      if (ev.key === "ArrowDown") {
        ev.preventDefault();
        state.paletteIndex = Math.min(state.paletteIndex + 1, state.paletteItems.length - 1);
        renderPaletteActive();
      } else if (ev.key === "ArrowUp") {
        ev.preventDefault();
        state.paletteIndex = Math.max(state.paletteIndex - 1, 0);
        renderPaletteActive();
      } else if (ev.key === "Enter") {
        ev.preventDefault();
        runPaletteItem(state.paletteIndex);
      }
    });
  }
}
