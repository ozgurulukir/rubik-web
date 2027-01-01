// htmx 4 lifecycle hooks, swap cleanup registry, and custom event bridges.

import { appEl, els, state, getCsrfToken } from "./context.js";
import { refreshBuffer, applyBufferState } from "./buffer.js";
import { captureSubagentViewState, restoreSubagentViewState } from "./subagents.js";
import { enhanceMarkdownBlocks } from "./transcript.js";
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

export function bindHtmxLifecycle() {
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
    // #tasks-list intentionally keeps polling while the drawer is closed (paused
    // only when document.hidden): SessionCoeffects builds TaskManager without
    // Kernel::Init, so no SSE event fires on task transitions and polling is what
    // keeps the Status toggle badge live.
    if (sourceId === "dmesg-list" && isBackgroundDmesg && (appEl.classList.contains("diff-collapsed") || state.paneTab !== "diagnostics")) {
      ev.preventDefault();
      return;
    }
    // #subagent-detail only polls while the Subagents tab is open (paused when
    // document.hidden). Spawn and state transitions arrive live over SSE via
    // SUBAGENT_STARTED / SUBAGENT_STATE_CHANGED, so busy-turn polling with the
    // drawer closed is dropped; polling while open keeps step counts, uptime,
    // and current operation fresh.
    const subagentsTabOpen = !appEl.classList.contains("diff-collapsed") && state.paneTab === "subagents";
    if (sourceId === "subagent-detail" && isEveryPoll && !subagentsTabOpen) {
      ev.preventDefault();
      return;
    }
    if (sourceId === "subagent-detail" || (ctx && ctx.target && ctx.target.id === "subagent-detail")) {
      captureSubagentViewState();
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
        if (status === 403) showToast("Security token expired. Reload the page and try again.", "error");
        else if (status === 404 || status === 410) showToast("Session is no longer available.", "error");
        else showToast(`Request failed (HTTP ${status}).`, "error");
        const target = resolveElement(ctx && ctx.target);
        const method = ctx && ctx.request && typeof ctx.request.method === "string"
          ? ctx.request.method.toUpperCase()
          : "";
        if (target && target.id === "buffer-recovery" && method && method !== "GET" && (status === 403 || status >= 500)) {
          document.dispatchEvent(new CustomEvent("rubik:refresh-buffer-recovery"));
        }
        if (target && target.id === "diff-files-strip" && method && method !== "GET" && (status === 403 || status >= 500)) {
          document.dispatchEvent(new CustomEvent("rubik:refresh-buffer-panel"));
        }
        const sourceId = ctx && ctx.sourceElement && ctx.sourceElement.id;
        if (sourceId === "composer-form") {
          document.dispatchEvent(new CustomEvent("rubik:turn-rejected", {
            detail: { status, error: status === 403 ? "Security token expired. Reload the page and try again." : `Request failed (HTTP ${status}).` }
          }));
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

  document.addEventListener("rubik:buffer-refresh", () => { refreshBuffer(); });
  document.addEventListener("rubik:buffer-state", (ev) => {
    if (ev && ev.detail && Array.isArray(ev.detail.dirty_files)) applyBufferState(ev.detail.dirty_files);
  });
  document.addEventListener("rubik:tasks-updated", (ev) => {
    const running = ev && ev.detail ? Number(ev.detail.running || 0) : 0;
    state.runningTasks = Number.isFinite(running) && running > 0 ? running : 0;
    if (els.btnToggleStatus) els.btnToggleStatus.classList.toggle("has-changes", state.runningTasks > 0);
  });
  document.addEventListener("rubik:subagents-updated", (ev) => {
    const running = ev && ev.detail ? Number(ev.detail.running || 0) : 0;
    state.runningSubagents = Number.isFinite(running) && running > 0 ? running : 0;
    if (els.btnToggleSubagents) els.btnToggleSubagents.classList.toggle("has-changes", state.runningSubagents > 0);
  });

  registerSwapHandler((target) => {
    if (target && target.id === "subagent-detail") restoreSubagentViewState(target);
    if (target && target.id === "timeline") enhanceMarkdownBlocks(target);
    if (target && target.id === "session-history-list") {
      target.querySelectorAll(".history-resume, .history-link").forEach((btn) => { btn.disabled = state.busy; });
    }
  });

  document.addEventListener("visibilitychange", () => {
    if (!document.hidden) {
      document.dispatchEvent(new CustomEvent("rubik:refresh-status"));
      const subagentsTabOpen = !appEl.classList.contains("diff-collapsed") && state.paneTab === "subagents";
      if (subagentsTabOpen) {
        document.dispatchEvent(new CustomEvent("rubik:refresh-subagents"));
      }
    }
  });
}
