// Pure helpers and shared constants (icons, escaping, time formatting).

export const THEME_STORAGE_KEY = "rubik-web-theme";
export const THEME_ICON_SUN = '<svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" aria-hidden="true"><circle cx="12" cy="12" r="4"/><path d="M12 2v2M12 20v2M4.9 4.9l1.4 1.4M17.7 17.7l1.4 1.4M2 12h2M20 12h2M4.9 19.1l1.4-1.4M17.7 6.3l1.4-1.4"/></svg>';
export const THEME_ICON_MOON = '<svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M21 12.8A9 9 0 1 1 11.2 3a7 7 0 0 0 9.8 9.8z"/></svg>';
export const CHEVRON_ICON = '<svg class="tool-chevron" width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="m9 18 6-6-6-6"/></svg>';
export const CHECK_ICON = '<svg width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.4" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M20 6 9 17l-5-5"/></svg>';
export const X_ICON = '<svg width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M18 6 6 18M6 6l12 12"/></svg>';
export const COPY_ICON = '<svg width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><rect x="9" y="9" width="12" height="12" rx="2"/><path d="M5 15H4a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h9a2 2 0 0 1 2 2v1"/></svg>';
export const TRASH_ICON = '<svg width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M3 6h18"/><path d="M8 6V4a2 2 0 0 1 2-2h4a2 2 0 0 1 2 2v2"/><path d="M19 6v14a2 2 0 0 1-2 2H7a2 2 0 0 1-2-2V6"/></svg>';
export const SIDEBAR_STORAGE_KEY = "rubik-web-sidebar-collapsed";

export function escapeHtml(str) {
  return String(str)
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
    .replace(/'/g, "&#39;");
}

export function prefersReducedMotion() {
  return typeof window.matchMedia === "function" &&
    window.matchMedia("(prefers-reduced-motion: reduce)").matches;
}

export function sanitizeUrl(href) {
  if (!href) return "";
  const trimmed = String(href).trim();
  if (/^[\/\\]{2}/.test(trimmed) || /^\/\\/.test(trimmed)) return "";
  if (/^(https?:|mailto:|\/|#)/i.test(trimmed)) return trimmed;
  return "";
}

export function formatJson(value) {
  if (typeof value === "string") return value;
  try {
    return JSON.stringify(value, null, 2);
  } catch (_err) {
    return String(value);
  }
}

export function extractToolPreview(args) {
  if (!args) return "";
  if (typeof args === "string") {
    try {
      return extractToolPreview(JSON.parse(args));
    } catch (_err) {
      return args.trim().split("\n")[0].slice(0, 72);
    }
  }
  if (typeof args === "object") {
    const keys = ["path", "file_path", "file", "query", "pattern", "command", "cmd", "url", "symbol", "name"];
    for (const key of keys) {
      if (args[key] !== undefined && args[key] !== null && String(args[key]).trim()) {
        return String(args[key]).trim().split("\n")[0].slice(0, 72);
      }
    }
  }
  return "";
}

export function normalizeToolName(name) {
  return String(name || "")
    .replace(/([a-z0-9])([A-Z])/g, "$1_$2")
    .replace(/([A-Z]+)([A-Z][a-z])/g, "$1_$2")
    .replace(/-/g, "_")
    .toLowerCase();
}

export const TOOL_VERBS = [
  [/(^|_)(read|view)(_|$)|(^|_)open_file(_|$)/, "Reading"],
  [/(^|_)write(_|$)|(^|_)create_file(_|$)/, "Creating"],
  [/(^|_)(edit|patch)(_|$)|(^|_)apply_patch(_|$)|(^|_)str_replace(_|$)/, "Editing"],
  [/(^|_)(grep|search|rg)(_|$)|(^|_)find_in(_|$)/, "Searching"],
  [/(^|_)(glob|ls)(_|$)|(^|_)find_files(_|$)|(^|_)list_files(_|$)/, "Finding files"],
  [/(^|_)(bash|exec|shell|terminal)(_|$)|(^|_)run_command(_|$)/, "Running"],
  [/(^|_)(web|fetch|http)(_|$)/, "Fetching"],
  [/(^|_)(subagent|delegate|spawn)(_|$)/, "Delegating"],
  [/(^|_)(test|lint)(_|$)/, "Checking"],
  [/(^|_)git(_|$)/, "Git"]
];

export function humanizeTool(name, args) {
  const normalized = normalizeToolName(name);
  const verbEntry = TOOL_VERBS.find(([pattern]) => pattern.test(normalized));
  let label = verbEntry ? verbEntry[1] : String(name || "tool").replace(/_/g, " ");
  if (!verbEntry) label = label.charAt(0).toUpperCase() + label.slice(1);
  let target = extractToolPreview(args);
  if (target && /(^|_)(read|edit|write|create|open|view)(_|$)/.test(normalized)) {
    target = target.split("/").pop() || target;
  }
  return { label, target };
}

export function relativeTime(isoValue) {
  if (!isoValue) return "";
  const then = new Date(isoValue).getTime();
  if (Number.isNaN(then)) return "";
  const diffSec = Math.max(0, Math.floor((Date.now() - then) / 1000));
  if (diffSec < 60) return "Just now";
  if (diffSec < 3600) return `${Math.floor(diffSec / 60)}m ago`;
  if (diffSec < 86400) return `${Math.floor(diffSec / 3600)}h ago`;
  const days = Math.floor(diffSec / 86400);
  if (days === 1) return "Yesterday";
  if (days < 7) return `${days}d ago`;
  return new Date(then).toLocaleDateString(undefined, { month: "short", day: "numeric" });
}

export function historyGroupLabel(isoValue) {
  if (!isoValue) return "Older";
  const then = new Date(isoValue);
  if (Number.isNaN(then.getTime())) return "Older";
  const now = new Date();
  const startOfDay = (d) => new Date(d.getFullYear(), d.getMonth(), d.getDate()).getTime();
  const diffDays = Math.floor((startOfDay(now) - startOfDay(then)) / 86400000);
  if (diffDays <= 0) return "Today";
  if (diffDays === 1) return "Yesterday";
  if (diffDays <= 7) return "Previous 7 days";
  return "Older";
}

export function historyEntryLabel(entry) {
  const rawLabel = (entry.last_prompt || "").trim();
  return !rawLabel || rawLabel === "No prompt" ? "New conversation" : rawLabel;
}

export function formatDuration(totalSeconds) {
  const sec = Math.max(0, Math.floor(Number(totalSeconds) || 0));
  if (sec < 60) return `${sec}s`;
  const min = Math.floor(sec / 60);
  if (min < 60) return `${min}m ${sec % 60}s`;
  return `${Math.floor(min / 60)}h ${min % 60}m`;
}

export function formatClockTime(isoValue) {
  if (!isoValue) return "";
  const date = new Date(isoValue);
  return Number.isNaN(date.getTime()) ? "" : date.toLocaleTimeString(undefined, { hour12: false });
}
