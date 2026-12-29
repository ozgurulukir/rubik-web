// Tool-call cards in the timeline backed by ERB partials and htmx morphing.

import { els, state, getActiveSessionId, getCsrfToken } from "./context.js";
import { CHECK_ICON, X_ICON } from "./util.js";
import { flushStreamingRender, hideThinking, clearTimelineEmpty, scrollTimeline } from "./timeline.js";

export const TOOL_STATUS_TITLES = {
  running: "Running",
  done: "Done",
  error: "Failed",
  muted: "Stopped"
};

let anonymousSeq = 0;

export function setToolStatus(card, kind) {
  const icon = card.querySelector(".tool-status-icon");
  if (!icon) return;
  icon.className = `tool-status-icon is-${kind}`;
  icon.innerHTML = kind === "done" ? CHECK_ICON : (kind === "error" ? X_ICON : "");
  icon.title = TOOL_STATUS_TITLES[kind] || "Failed";
  card.dataset.toolStatus = kind;
}

function resolveToolEntry(data, isResult) {
  const name = data.name || data.tool || "tool";
  const explicitKey = data.tool_call_id || data.call_id || data.id || null;
  let entry = explicitKey ? state.toolCards.get(explicitKey) : null;

  if (!entry && isResult) {
    entry = state.runningTools.find((item) => item.name === name && !item.done) || null;
  }

  if (!entry) {
    const key = explicitKey || `anon_${++anonymousSeq}`;
    const placeholder = document.createElement("div");
    placeholder.className = "tool-card";
    placeholder.dataset.toolKey = String(key);
    placeholder.dataset.toolName = String(name);
    placeholder.dataset.toolStatus = isResult ? "done" : "running";
    if (els.timeline) els.timeline.appendChild(placeholder);
    entry = { key: String(key), name, el: placeholder, done: false, queue: Promise.resolve() };
    state.toolCards.set(entry.key, entry);
    state.runningTools.push(entry);
  }
  return entry;
}

async function swapToolCardHtml(entry, html) {
  const current = entry.el;
  if (!current || !current.isConnected) return;
  const template = document.createElement("template");
  template.innerHTML = html.trim();
  const next = template.content.firstElementChild;
  if (!next) return;

  if (window.htmx && typeof window.htmx.swap === "function" && current.dataset.hydrated === "true") {
    const wasOpen = Boolean(current.querySelector("details") && current.querySelector("details").open);
    await window.htmx.swap({ target: current, text: html.trim(), swap: "outerMorph" });
    const morphed = next.id ? (document.getElementById(next.id) || current) : current;
    if (!morphed.isConnected) return;
    morphed.dataset.hydrated = "true";
    if (wasOpen) {
      const details = morphed.querySelector("details");
      if (details) details.open = true;
    }
    entry.el = morphed;
  } else {
    current.replaceWith(next);
    next.dataset.hydrated = "true";
    entry.el = next;
  }
  if (window.htmx && typeof window.htmx.process === "function") {
    window.htmx.process(entry.el);
  }
  if (entry.finalStatus && entry.el.dataset.toolStatus === "running") {
    setToolStatus(entry.el, entry.finalStatus);
  }
  scrollTimeline();
}

export function upsertToolCard(data, isResult) {
  flushStreamingRender();
  hideThinking();
  clearTimelineEmpty();

  const entry = resolveToolEntry(data, isResult);
  if (isResult) entry.done = true;

  const payload = {
    ...data,
    tool_call_id: entry.key,
    name: data.name || data.tool || entry.name,
    is_result: Boolean(isResult)
  };
  const activeSessionId = encodeURIComponent(getActiveSessionId());

  // Serialize per-card partial fetches so a slow tool_call never overwrites a tool_result.
  entry.queue = entry.queue.then(async () => {
    try {
      const res = await fetch(`/sessions/${activeSessionId}/partials/tool_card`, {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          "X-CSRF-Token": getCsrfToken()
        },
        body: JSON.stringify(payload)
      });
      if (!res.ok) return;
      const html = await res.text();
      await swapToolCardHtml(entry, html);
    } catch (_err) {
      // Ignore transient errors or aborted requests during session switch.
    }
  });
  scrollTimeline();
  return entry.queue;
}

export function finalizeRunningTools(finalStatus) {
  const mapped = finalStatus === "done" ? "done" : "muted";
  state.runningTools.forEach((entry) => {
    if (entry.done) return;
    entry.done = true;
    entry.finalStatus = mapped;
    if (entry.el && entry.el.isConnected) setToolStatus(entry.el, mapped);
  });
  state.runningTools = [];
  for (const [key, entry] of state.toolCards) {
    if (entry.done) state.toolCards.delete(key);
  }
}