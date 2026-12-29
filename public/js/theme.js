// Dark/light theme preference.

import { els } from "./context.js";
import { THEME_STORAGE_KEY, THEME_ICON_SUN, THEME_ICON_MOON } from "./util.js";

// Matches --canvas in public/css/tokens.css for each theme.
const THEME_COLORS = { light: "#fbfaf8", dark: "#141312" };

export function preferredTheme() {
  try {
    if (typeof window.matchMedia === "function" &&
        window.matchMedia("(prefers-color-scheme: light)").matches) {
      return "light";
    }
  } catch (_err) {
    // Fall through to the dark default below.
  }
  return "dark";
}

export function readStoredTheme() {
  try {
    const stored = window.localStorage.getItem(THEME_STORAGE_KEY);
    if (stored === "light" || stored === "dark") return stored;
  } catch (_err) {
    // Ignore storage errors in restricted browsing contexts.
  }
  return preferredTheme();
}

export function applyTheme(theme) {
  const normalized = theme === "light" ? "light" : "dark";
  document.documentElement.setAttribute("data-theme", normalized);
  const themeColorMeta = document.querySelector('meta[name="theme-color"]');
  if (themeColorMeta) themeColorMeta.setAttribute("content", THEME_COLORS[normalized]);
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
  if (els.btnThemeToggle && els.btnThemeToggle.dataset.rubikBound !== "true") {
    els.btnThemeToggle.dataset.rubikBound = "true";
    els.btnThemeToggle.addEventListener("click", toggleTheme);
  }
}
