// Sidebar chrome: collapse/restore preference, mobile open/close.

import { appEl, els } from "./context.js";
import { SIDEBAR_STORAGE_KEY } from "./util.js";

function activeElementInSidebar() {
  const active = document.activeElement;
  return Boolean(active && active.closest && active.closest("#sidebar"));
}

function returnFocusToMenu() {
  if (els.btnMenu) els.btnMenu.focus();
}

// Every mobile close path (backdrop click, transcript selection, Escape,
// toggle button) returns focus to the menu button instead of dropping it
// on <body> when the focused sidebar content is hidden.
export function closeMobileSidebar({ restoreFocus = false } = {}) {
  if (!appEl.classList.contains("sidebar-open")) return;
  const focusWasInSidebar = activeElementInSidebar();
  appEl.classList.remove("sidebar-open");
  if (els.btnMenu) els.btnMenu.setAttribute("aria-expanded", "false");
  if (restoreFocus || focusWasInSidebar) returnFocusToMenu();
}

export function toggleSidebar() {
  if (window.innerWidth <= 1024) {
    const open = appEl.classList.toggle("sidebar-open");
    if (els.btnMenu) els.btnMenu.setAttribute("aria-expanded", String(open));
    if (open && els.btnNewSession) els.btnNewSession.focus({ preventScroll: true });
    if (!open && activeElementInSidebar()) returnFocusToMenu();
  } else {
    const collapsed = appEl.classList.toggle("sidebar-collapsed");
    if (els.btnMenu) els.btnMenu.setAttribute("aria-expanded", String(!collapsed));
    try {
      window.localStorage.setItem(SIDEBAR_STORAGE_KEY, collapsed ? "1" : "0");
    } catch (_err) {
      // Ignore storage errors in restricted browsing contexts.
    }
    // Collapsing hides the sidebar (including the collapse button itself),
    // so move focus back to the always-visible menu toggle.
    if (collapsed && activeElementInSidebar()) returnFocusToMenu();
  }
}

export function restoreSidebarPreference() {
  try {
    if (window.localStorage.getItem(SIDEBAR_STORAGE_KEY) === "1" && window.innerWidth > 1024) {
      appEl.classList.add("sidebar-collapsed");
      if (els.btnMenu) els.btnMenu.setAttribute("aria-expanded", "false");
    }
  } catch (_err) {
    // Ignore storage errors in restricted browsing contexts.
  }
}

export function bindSidebar() {
  if (els.btnMenu && els.btnMenu.dataset.rubikBound !== "true") {
    els.btnMenu.dataset.rubikBound = "true";
    els.btnMenu.addEventListener("click", toggleSidebar);
  }
  if (els.btnCollapseSidebar && els.btnCollapseSidebar.dataset.rubikBound !== "true") {
    els.btnCollapseSidebar.dataset.rubikBound = "true";
    els.btnCollapseSidebar.addEventListener("click", toggleSidebar);
  }
  if (els.sidebarBackdrop && els.sidebarBackdrop.dataset.rubikBound !== "true") {
    els.sidebarBackdrop.dataset.rubikBound = "true";
    els.sidebarBackdrop.addEventListener("click", () => closeMobileSidebar({ restoreFocus: true }));
  }
}
