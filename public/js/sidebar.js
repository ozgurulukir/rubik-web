// Sidebar chrome: collapse/restore preference, mobile open/close.

import { appEl, els } from "./context.js";
import { SIDEBAR_STORAGE_KEY } from "./util.js";
import { createNewSession } from "./sessions.js";

export function closeMobileSidebar() {
  appEl.classList.remove("sidebar-open");
  if (els.btnMenu) els.btnMenu.setAttribute("aria-expanded", "false");
}

export function toggleSidebar() {
  if (window.innerWidth <= 1024) {
    const open = appEl.classList.toggle("sidebar-open");
    if (els.btnMenu) els.btnMenu.setAttribute("aria-expanded", String(open));
    if (open && els.btnNewSession) els.btnNewSession.focus();
  } else {
    const collapsed = appEl.classList.toggle("sidebar-collapsed");
    if (els.btnMenu) els.btnMenu.setAttribute("aria-expanded", String(!collapsed));
    try {
      window.localStorage.setItem(SIDEBAR_STORAGE_KEY, collapsed ? "1" : "0");
    } catch (_err) {
      // Ignore storage errors in restricted browsing contexts.
    }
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
  if (bindSidebar._bound) return;
  bindSidebar._bound = true;
  if (els.btnMenu) els.btnMenu.addEventListener("click", toggleSidebar);
  if (els.btnCollapseSidebar) els.btnCollapseSidebar.addEventListener("click", toggleSidebar);
  if (els.sidebarBackdrop) els.sidebarBackdrop.addEventListener("click", closeMobileSidebar);
  if (els.btnNewSession) els.btnNewSession.addEventListener("click", createNewSession);
}
