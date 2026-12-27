// Tool-call cards in the timeline.

import { els, state } from "./context.js";
import { CHEVRON_ICON, CHECK_ICON, X_ICON, formatJson, humanizeTool } from "./util.js";
import { flushStreamingRender, hideThinking, clearTimelineEmpty, scrollTimeline } from "./timeline.js";

export const TOOL_STATUS_TITLES = {
  running: "Running",
  done: "Done",
  error: "Failed",
  muted: "Stopped"
};

export function setToolStatus(card, kind) {
  const icon = card.querySelector(".tool-status-icon");
  if (!icon) return;
  icon.className = `tool-status-icon is-${kind}`;
  icon.innerHTML = kind === "done" ? CHECK_ICON : (kind === "error" ? X_ICON : "");
  icon.title = TOOL_STATUS_TITLES[kind] || "Failed";
}

export function upsertToolCard(data, isResult) {
  flushStreamingRender();
  hideThinking();
  clearTimelineEmpty();
  const name = data.name || data.tool || "tool";
  const explicitKey = data.tool_call_id || data.id || null;
  let entry = explicitKey ? state.toolCards.get(explicitKey) : null;

  if (!entry && isResult) {
    entry = state.runningTools.find((item) => item.name === name && !item.done) || null;
  }

  if (!entry) {
    const wrapper = document.createElement("div");
    wrapper.className = "tool-card";
    wrapper.innerHTML = `
      <details class="tool-card-inner">
        <summary>
          ${CHEVRON_ICON}
          <span class="tool-label"></span>
          <span class="tool-target"></span>
          <span class="tool-status-icon is-running" title="Running"></span>
        </summary>
        <div class="tool-section tool-args-section">
          <div class="tool-section-label">Details</div>
          <pre class="tool-pre tool-args"></pre>
        </div>
        <div class="tool-section tool-output-section hidden">
          <div class="tool-section-label">Output</div>
          <pre class="tool-pre tool-output"></pre>
        </div>
      </details>
    `;
    els.timeline.appendChild(wrapper);
    entry = { name, el: wrapper, done: false };
    if (explicitKey) state.toolCards.set(explicitKey, entry);
    state.runningTools.push(entry);
  }

  const card = entry.el;
  const rawArgs = data.arguments !== undefined ? data.arguments : data.args;

  if (!isResult && rawArgs !== undefined) {
    const { label, target } = humanizeTool(name, rawArgs);
    card.querySelector(".tool-label").textContent = label;
    card.querySelector(".tool-target").textContent = target;
    card.querySelector(".tool-args").textContent = `${name}\n${formatJson(rawArgs)}`;
  } else if (!isResult) {
    card.querySelector(".tool-label").textContent = humanizeTool(name, null).label;
    card.querySelector(".tool-args").textContent = name;
  }

  if (isResult) {
    entry.done = true;
    const isError = Boolean(data.error || data.status === "error");
    setToolStatus(card, isError ? "error" : "done");

    const outputSection = card.querySelector(".tool-output-section");
    outputSection.classList.remove("hidden");
    const output = data.output !== undefined ? data.output : data.result;
    card.querySelector(".tool-output").textContent = formatJson(output ?? "");
  }

  scrollTimeline();
}

export function finalizeRunningTools(finalStatus) {
  state.runningTools.forEach((entry) => {
    if (entry.done) return;
    entry.done = true;
    setToolStatus(entry.el, finalStatus === "done" ? "done" : "muted");
  });
  state.runningTools = [];
  for (const [key, entry] of state.toolCards) {
    if (entry.done) state.toolCards.delete(key);
  }
}
