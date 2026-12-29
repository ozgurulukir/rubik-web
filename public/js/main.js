// Boot: wire feature bindings, then hydrate the workspace.
// Loaded by /app.js (type=module); vendored UMD globals (marked,
// hljs, Diff2Html) are classic scripts that run before modules.

import { appEl, els, state, getCsrfToken } from "./context.js";
import { readStoredTheme, applyTheme, bindTheme } from "./theme.js";
import { restoreSidebarPreference, bindSidebar, closeMobileSidebar } from "./sidebar.js";
import { setGreeting, updateSendState, bindTimeline } from "./timeline.js";
import { bindComposer, refreshModels } from "./composer.js";
import { bindGoalMode, refreshGoalStatus } from "./goal.js";
import { refreshBuffer, bindBuffer, hideConflicts } from "./buffer.js";
import { bindQualityActions } from "./quality_actions.js";
import { bindPane, setDiffPaneOpen } from "./pane.js";
import { bindPalette, isPaletteOpen, openPalette, closePalette } from "./palette.js";
import { hydrateActiveSession, refreshHistory, bindSessions } from "./sessions.js";
import { refreshSubagents } from "./subagents.js";
import { connectEvents, disconnectEvents } from "./events.js";
import { showToast } from "./toast.js";

const ALLOWED_TOAST_KINDS = new Set(["info", "success", "warning", "error"]);

const swapHandlers = new Set();
const swapCleanups = new WeakMap();
const CLEANUP_ATTR = "data-rubik-cleanup";
const NON_DESTRUCTIVE_SWAPS = new Set(["none", "beforeend", "afterbegin", "beforebegin", "afterend"]);

// Register an idempotent widget initializer for htmx:after:swap.
// Returning a function registers cleanup run before re-init or swap replacement.
export function registerSwapHandler(handler) {
  if (typeof handler !== "function") return () => {};
  swapHandlers.add(handler);
  return () => swapHandlers.delete(handler);
}

function resolveElement(target) {
  if (!target) return null;
  if (typeof target === "string") return document.querySelector(target);
  return typeof target === "object" ? target : null;
}

function drainSwapCleanups(node) {
  const cleanups = swapCleanups.get(node);
  if (!cleanups) return;
  swapCleanups.delete(node);
  if (typeof node.removeAttribute === "function") node.removeAttribute(CLEANUP_ATTR);
  cleanups.forEach((fn) => {
    try { fn(); } catch (err) { console.error("[rubik-web] swap cleanup failed", err); }
  });
}

function runSwapCleanups(target, includeDescendants = true) {
  if (!target || typeof target !== "object") return;
  drainSwapCleanups(target);
  // htmx:before:cleanup only fires on [data-htmx-powered] nodes; mark tracked
  // targets so replacing a container also drains nested cleanups without a
  // global MutationObserver or strong references to detached nodes.
  if (includeDescendants && typeof target.querySelectorAll === "function") {
    target.querySelectorAll(`[${CLEANUP_ATTR}]`).forEach(drainSwapCleanups);
  }
}

function cleanupBeforeSwap(detail) {
  const tasks = detail && Array.isArray(detail.tasks) ? detail.tasks : null;
  if (tasks && tasks.length > 0) {
    tasks.forEach((task) => {
      const style = task && task.swapSpec && task.swapSpec.style;
      if (style && NON_DESTRUCTIVE_SWAPS.has(style)) return;
      runSwapCleanups(resolveElement(task && task.target));
    });
    return;
  }
  runSwapCleanups(resolveElement(detail && detail.ctx && detail.ctx.target));
}

function runSwapHandlers(target, detail) {
  runSwapCleanups(target, false);
  const nextCleanups = [];
  swapHandlers.forEach((handler) => {
    try {
      const cleanup = handler(target, detail);
      if (typeof cleanup === "function") nextCleanups.push(cleanup);
    } catch (err) {
      console.error("[rubik-web] swap handler failed", err);
    }
  });
  if (nextCleanups.length > 0 && target && typeof target === "object") {
    swapCleanups.set(target, nextCleanups);
    if (typeof target.setAttribute === "function") target.setAttribute(CLEANUP_ATTR, "");
  }
}

function bindHtmxLifecycle() {
  if (bindHtmxLifecycle._bound) return;
  bindHtmxLifecycle._bound = true;

  document.addEventListener("htmx:config:request", (ev) => {
    const headers = ev && ev.detail && ev.detail.ctx && ev.detail.ctx.request && ev.detail.ctx.request.headers;
    if (!headers) return;
    const action = ev.detail.ctx.request.action;
    if (action) {
      try {
        if (new URL(action, window.location.href).origin !== window.location.origin) return;
      } catch (_err) {
        return;
      }
    }
    const token = getCsrfToken();
    if (token) headers["X-CSRF-Token"] = token;
  });

  document.addEventListener("htmx:before:request", (ev) => {
    const ctx = ev && ev.detail && ev.detail.ctx;
    const sourceEventType = ctx && ctx.sourceEvent && ctx.sourceEvent.type;
    const isEveryPoll = sourceEventType === "every";
    if (isEveryPoll && document.hidden) {
      ev.preventDefault();
      return;
    }
    const sourceId = ctx && ctx.sourceElement && ctx.sourceElement.id;
    const isBackgroundDmesg = isEveryPoll || sourceEventType === "load" || sourceEventType === "rubik:refresh-status";
    if (sourceId === "dmesg-list" && isBackgroundDmesg && (appEl.classList.contains("diff-collapsed") || state.paneTab !== "diagnostics")) {
      ev.preventDefault();
    }
  });

  document.addEventListener("htmx:before:swap", (ev) => {
    const ctx = ev && ev.detail && ev.detail.ctx;
    const response = ctx && ctx.response;
    if (response && response.status >= 400) {
      const contentType = response.headers && response.headers.get("content-type");
      if (!contentType || !contentType.includes("text/html")) {
        ev.preventDefault();
        const status = response.status;
        if (status === 403) {
          showToast("Security token expired. Reload the page and try again.", "error");
        } else if (status === 404 || status === 410) {
          showToast("Session is no longer available.", "error");
        } else {
          showToast(`Request failed (HTTP ${status}).`, "error");
        }
        const target = resolveElement(ctx && ctx.target);
        const method = ctx && ctx.request && typeof ctx.request.method === "string"
          ? ctx.request.method.toUpperCase()
          : "";
        if (target && target.id === "buffer-recovery" && method && method !== "GET" && (status === 403 || status >= 500)) {
          document.dispatchEvent(new CustomEvent("rubik:refresh-buffer-recovery"));
        }
        return;
      }
    }
    cleanupBeforeSwap(ev && ev.detail);
  });

  // htmx dispatches htmx:after:swap on sourceElement, not ctx.target.
  document.addEventListener("htmx:after:swap", (ev) => {
    const ctxTarget = resolveElement(ev && ev.detail && ev.detail.ctx && ev.detail.ctx.target);
    const target = (ctxTarget && ctxTarget.isConnected !== false)
      ? ctxTarget
      : (ev && ev.target) || document.body;
    runSwapHandlers(target, ev && ev.detail);
  });

  document.addEventListener("htmx:before:cleanup", (ev) => {
    runSwapCleanups(ev && ev.target);
  });

  document.addEventListener("rubik:toast", (ev) => {
    const detail = ev && ev.detail;
    if (!detail || typeof detail.message !== "string" || !detail.message) return;
    const kind = ALLOWED_TOAST_KINDS.has(detail.kind) ? detail.kind : "info";
    showToast(detail.message, kind);
  });

  document.addEventListener("rubik:buffer-refresh", () => {
    refreshBuffer();
  });

  document.addEventListener("rubik:tasks-updated", (ev) => {
    const running = ev && ev.detail ? Number(ev.detail.running || 0) : 0;
    if (els.btnToggleStatus) els.btnToggleStatus.classList.toggle("has-changes", running > 0);
  });

  document.addEventListener("visibilitychange", () => {
    if (!document.hidden) document.dispatchEvent(new CustomEvent("rubik:refresh-status"));
  });
}

function bindGlobalKeys() {
  if (bindGlobalKeys._bound) return;
  bindGlobalKeys._bound = true;
  document.addEventListener("keydown", (ev) => {
    if ((ev.ctrlKey || ev.metaKey) && ev.key.toLowerCase() === "k") {
      ev.preventDefault();
      if (isPaletteOpen()) closePalette();
      else openPalette();
      return;
    }

    if (ev.key === "/" && !isPaletteOpen() && !ev.ctrlKey && !ev.metaKey && !ev.altKey) {
      const target = ev.target;
      const tag = target && target.tagName ? target.tagName.toLowerCase() : "";
      if (tag !== "input" && tag !== "textarea" && tag !== "select" && !(target && target.isContentEditable)) {
        ev.preventDefault();
        if (els.promptInput) els.promptInput.focus();
        return;
      }
    }

    if (ev.key !== "Escape") return;
    if (isPaletteOpen()) {
      closePalette();
      ev.preventDefault();
      return;
    }
    if (els.btnStop && !els.btnStop.classList.contains("hidden") && !els.btnStop.disabled) {
      ev.preventDefault();
      els.btnStop.click();
      return;
    }

    if (appEl.classList.contains("sidebar-open")) {
      closeMobileSidebar();
      if (els.btnMenu) els.btnMenu.focus();
      ev.preventDefault();
      return;
    }

    if (window.innerWidth <= 1024 && !appEl.classList.contains("diff-collapsed")) {
      setDiffPaneOpen(false);
      let toggleEl = els.btnToggleDiff;
      if (state.paneTab === "subagents") toggleEl = els.btnToggleSubagents;
      else if (state.paneTab === "tasks" || state.paneTab === "diagnostics") toggleEl = els.btnToggleStatus;
      if (toggleEl) toggleEl.focus();
      ev.preventDefault();
      return;
    }

    let dismissed = false;
    if (els.conflictBanner && !els.conflictBanner.classList.contains("hidden")) {
      hideConflicts();
      dismissed = true;
    }
    const errorNotices = els.timeline ? els.timeline.querySelectorAll(".notice-error") : [];
    if (errorNotices.length > 0) {
      errorNotices.forEach((el) => el.remove());
      dismissed = true;
    }
    if (dismissed) ev.preventDefault();
  });
}

if (appEl && appEl.dataset.rubikBooted !== "true") {
  appEl.dataset.rubikBooted = "true";
  bindTheme();
  bindSidebar();
  bindTimeline();
  bindComposer();
  bindGoalMode();
  bindSessions();
  bindPane();
  bindBuffer();
  bindQualityActions();
  bindPalette();
  bindHtmxLifecycle();
  bindGlobalKeys();

  window.addEventListener("beforeunload", disconnectEvents);

  applyTheme(readStoredTheme());
  restoreSidebarPreference();
  setGreeting();
  // connectEvents closes any existing source first; disconnect here too
  // so a duplicate boot can never leave two EventSources feeding chunks.
  disconnectEvents();
  connectEvents();
  hydrateActiveSession();
  refreshBuffer();
  refreshModels();
  refreshHistory();
  refreshSubagents();
  refreshGoalStatus();
  updateSendState();
  if (els.promptInput && window.innerWidth > 640) els.promptInput.focus();
}
