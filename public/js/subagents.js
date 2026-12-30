// Subagent tracking: SSE event classification, htmx refresh trigger, markdown/scroll hooks.

import { state } from "./context.js";
import { renderMarkdown } from "./markdown.js";
import { openPaneTab } from "./pane.js";

const SUBAGENT_DEFAULT_STATUS = {
  subagent_started: "started",
  subagent_state_changed: "updated",
  subagent_completed: "completed",
  subagent_error_paused: "error_paused",
  subagent_budget_exhausted: "budget_exhausted",
  subagent_context_compacted: "context_compacted",
  subagent_auto_apply_failed: "auto_apply_failed",
  subagent_question: "question",
  subagent_message_to_parent: "message",
  unit_state_changed: "updated"
};

let savedScrollTop = 0;
let savedNearBottom = true;
let savedOpenDetails = [];
let savedFocusedId = null;

export function subagentEventStatus(data, eventName) {
  const raw = data.to_state || data.state || data.status || SUBAGENT_DEFAULT_STATUS[eventName] || "info";
  return String(raw);
}

export function subagentEventSummary(data, eventName) {
  if ((eventName === "unit_state_changed" || eventName === "subagent_state_changed") && (data.from_state || data.to_state)) {
    const transition = [data.from_state, data.to_state].filter(Boolean).join(" → ");
    const reason = data.reason ? ` — ${String(data.reason).split("\n")[0]}` : "";
    return `${transition}${reason}`.slice(0, 300);
  }
  const raw = data.message || data.summary || data.error || data.reason || data.output || data.text || data.state || data.status || "";
  return String(raw).split("\n")[0].slice(0, 300);
}

export function resetSubagentUiState() {
  savedScrollTop = 0;
  savedNearBottom = true;
  savedOpenDetails = [];
  savedFocusedId = null;
}

export function refreshSubagents() {
  document.dispatchEvent(new CustomEvent("rubik:refresh-subagents"));
}

export function captureSubagentViewState() {
  const detail = document.getElementById("subagent-detail");
  if (detail) {
    savedNearBottom = detail.scrollHeight - detail.scrollTop - detail.clientHeight < 80;
    savedScrollTop = detail.scrollTop;
    savedOpenDetails = Array.from(detail.querySelectorAll("details"))
      .map((el, idx) => (el.open ? idx : -1))
      .filter((idx) => idx >= 0);
  }
  const tabs = document.getElementById("subagent-tabs");
  savedFocusedId = (document.activeElement && tabs && tabs.contains(document.activeElement))
    ? document.activeElement.dataset.subagentId || null
    : null;
}

export function restoreSubagentViewState(target) {
  if (!target || target.id !== "subagent-detail") return;
  target.querySelectorAll("[data-markdown-raw='true']").forEach((el) => {
    const raw = el.textContent || "";
    el.removeAttribute("data-markdown-raw");
    el.innerHTML = renderMarkdown(raw);
  });
  if (savedOpenDetails.length > 0) {
    const allDetails = target.querySelectorAll("details");
    savedOpenDetails.forEach((idx) => {
      if (allDetails[idx]) allDetails[idx].open = true;
    });
  }
  target.scrollTop = savedNearBottom ? target.scrollHeight : savedScrollTop;
  if (savedFocusedId) {
    const tabs = document.getElementById("subagent-tabs");
    const refocus = tabs && Array.from(tabs.querySelectorAll("[data-subagent-id]"))
      .find((btn) => btn.dataset.subagentId === savedFocusedId);
    if (refocus) refocus.focus();
  }
}

export function handleSubagentSseEvent(eventName, data) {
  const id = data.subagent_id || data.unit_id || data.agent_id || data.id || data.sender_id || data.name || null;
  const status = subagentEventStatus(data, eventName);
  const isActivation = eventName === "subagent_started"
    || ((eventName === "unit_state_changed" || eventName === "subagent_state_changed")
      && (status === "active" || status === "running"));
  if (state.subagentAutoOpenPending && state.busy && (isActivation || id)) {
    state.subagentAutoOpenPending = false;
    if (id) {
      state.selectedSubagentId = String(id);
      const hidden = document.getElementById("subagent-selected-id");
      if (hidden) hidden.value = String(id);
    }
    openPaneTab("subagents");
  }
  // #subagent-detail refreshes declaratively via hx-trigger for subagent_* / unit_state_changed.
}
