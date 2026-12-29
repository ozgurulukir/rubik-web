// Dark/light theme preference.

import { els } from "./context.js";
import { THEME_STORAGE_KEY, THEME_ICON_SUN, THEME_ICON_MOON } from "./util.js";

export function readStoredTheme() {
  try {
    const stored = window.localStorage.getItem(THEME_STORAGE_KEY);
    return stored === "light" ? "light" : "dark";
  } catch (_err) {
    return "dark";
  }
}

export function applyTheme(theme) {
  const normalized = theme === "light" ? "light" : "dark";
  document.documentElement.setAttribute("data-theme", normalized);
  if (els.btnThemeToggle) {
    els.btnThemeToggle.innerHTML = normalized === "light" ? THEME_ICON_MOON : THEME_ICON_SUN;
    els.btnThemeToggle.setAttribute("aria-pressed", String(normalized === "light"));
  }
}

export function toggleTheme() {
  const current = document.documentElement.getAttribute("data-theme") === "light" ? "light" : "dark";
  const next = current === "light" ? "dark" : "light";
  applyTheme(next);
  try {
    window.localStorage.setItem(THEME_STORAGE_KEY, next);
  } catch (_err) {
    // Ignore storage errors in restricted browsing contexts.
  }
}

export function bindTheme() {
  if (bindTheme._bound) return;
  bindTheme._bound = true;
  if (els.btnThemeToggle) els.btnThemeToggle.addEventListener("click", toggleTheme);
}
