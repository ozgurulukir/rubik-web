// Subagent tracking: event classification, grouping, tab list, polling refresh.

import { els, state, getActiveSessionId } from "./context.js";
import { openPaneTab } from "./pane.js";
import { renderSubagentDetail } from "./subagent-detail.js";

export const SUBAGENT_EVENT_LABELS = {
  subagent_completed: "Completed",
  subagent_error_paused: "Paused on error",
  subagent_budget_exhausted: "Step budget exhausted",
  subagent_context_compacted: "Context compacted",
  subagent_auto_apply_failed: "Auto-apply failed",
  subagent_question: "Asked a question",
  subagent_message_to_parent: "Message to Rubik",
  unit_state_changed: "State change"
};

export const SUBAGENT_DEFAULT_STATUS = {
  subagent_completed: "completed",
  subagent_error_paused: "error_paused",
  subagent_budget_exhausted: "budget_exhausted",
  subagent_context_compacted: "context_compacted",
  subagent_auto_apply_failed: "auto_apply_failed",
  subagent_question: "question",
  subagent_message_to_parent: "message",
  unit_state_changed: "updated"
};

export function subagentEventStatus(data, eventName) {
  const raw = data.to_state || data.state || data.status || SUBAGENT_DEFAULT_STATUS[eventName] || "info";
  return String(raw);
}

export function subagentEventSummary(data, eventName) {
  if (eventName === "unit_state_changed" && (data.from_state || data.to_state)) {
    const transition = [data.from_state, data.to_state].filter(Boolean).join(" → ");
    const reason = data.reason ? ` — ${String(data.reason).split("\n")[0]}` : "";
    return `${transition}${reason}`.slice(0, 300);
  }
  const raw = data.message || data.summary || data.error || data.reason || data.output || data.text || "";
  return String(raw).split("\n")[0].slice(0, 300);
}

export function classifySubagentState(stateText) {
  const s = String(stateText || "").toLowerCase();
  if (/error|fail|paused_error|budget_exhausted|auto_apply/.test(s)) return "error";
  if (/(^|_)(running|active|executing)(_|$)/.test(s)) return "running";
  if (/complete|done|reaped|disposed|settled/.test(s)) return "done";
  if (/pending|queued|spawning|waiting|paused|canceling|question|message/.test(s)) return "waiting";
  return "idle";
}

export function subagentBadgeClass(kind) {
  if (kind === "running") return "badge-accent";
  if (kind === "done") return "badge-success";
  if (kind === "error") return "badge-error";
  if (kind === "waiting") return "badge-dirty";
  return "badge-muted";
}

export function humanizeSubagentState(stateText) {
  const text = String(stateText || "").replace(/_/g, " ").trim();
  return text ? text.charAt(0).toUpperCase() + text.slice(1) : "Unknown";
}

export function groupSubagents() {
  const byId = new Map();
  const ensure = (id) => {
    if (!byId.has(id)) byId.set(id, { id, events: [], live: null });
    return byId.get(id);
  };
  (Array.isArray(state.liveSubagents) ? state.liveSubagents : []).forEach((live) => {
    if (live && live.id) ensure(String(live.id)).live = live;
  });
  (Array.isArray(state.subagents) ? state.subagents : []).forEach((entry) => {
    ensure(entry.id ? String(entry.id) : "(no id)").events.push(entry);
  });
  const groups = Array.from(byId.values());
  groups.forEach((group) => {
    group.lastEvent = group.events[group.events.length - 1] || null;
    const stateText = group.live ? group.live.state : group.lastEvent ? group.lastEvent.status : "";
    group.kind = classifySubagentState(stateText);
    group.stateLabel = humanizeSubagentState(stateText);
    const payload = group.lastEvent ? group.lastEvent.payload : null;
    group.label = String(
      (group.live && (group.live.role || group.live.type))
      || (payload && payload.role)
      || group.id
    );
    group.timestamp = (group.live && group.live.started_at)
      || (group.lastEvent && group.lastEvent.timestamp)
      || null;
  });
  groups.sort((a, b) => {
    const rank = (kind) => (kind === "running" ? 0 : kind === "waiting" ? 1 : kind === "error" ? 2 : 3);
    const byKind = rank(a.kind) - rank(b.kind);
    if (byKind !== 0) return byKind;
    return (Date.parse(b.timestamp) || 0) - (Date.parse(a.timestamp) || 0);
  });
  return groups;
}

export function renderSubagents() {
  if (!els.subagentsTabs || !els.subagentDetail) return;
  const groups = groupSubagents();
  const runningCount = groups.filter((group) => group.kind === "running").length;

  if (els.subagentsToggleCount) {
    els.subagentsToggleCount.textContent = String(groups.length);
    els.subagentsToggleCount.classList.toggle("hidden", groups.length === 0);
    els.subagentsToggleCount.classList.toggle("is-running", runningCount > 0);
    els.subagentsToggleCount.classList.toggle("is-done", groups.length > 0 && groups.every((group) => group.kind === "done"));
  }
  if (els.subagentsTabCount) {
    els.subagentsTabCount.textContent = String(groups.length);
    els.subagentsTabCount.classList.toggle("hidden", groups.length === 0);
    els.subagentsTabCount.classList.toggle("has-items", runningCount > 0 || groups.some((g) => g.kind === "error"));
  }
  if (els.btnToggleSubagents) {
    els.btnToggleSubagents.classList.toggle("has-changes", runningCount > 0);
  }
  if (els.subagentsLiveSummary) {
    els.subagentsLiveSummary.textContent = groups.length === 0
      ? "No subagents yet"
      : runningCount > 0
        ? `${runningCount} running · ${groups.length} total`
        : `${groups.length} subagent${groups.length === 1 ? "" : "s"}`;
  }

  if (state.selectedSubagentId && !groups.some((group) => group.id === state.selectedSubagentId)) {
    state.selectedSubagentId = null;
  }
  if (!state.selectedSubagentId && groups.length > 0) {
    const preferred = groups.find((group) => group.kind === "running") || groups[0];
    state.selectedSubagentId = preferred.id;
  }

  const focusedId = document.activeElement && els.subagentsTabs.contains(document.activeElement)
    ? document.activeElement.dataset.subagentId
    : null;
  els.subagentsTabs.innerHTML = "";
  els.subagentsTabs.classList.toggle("hidden", groups.length === 0);
  groups.forEach((group) => {
    const btn = document.createElement("button");
    btn.type = "button";
    btn.className = `subagent-tab-btn${group.id === state.selectedSubagentId ? " is-active" : ""}`;
    btn.dataset.subagentId = group.id;
    btn.setAttribute("aria-pressed", String(group.id === state.selectedSubagentId));
    btn.setAttribute("aria-label", `${group.label} (${group.stateLabel})`);
    btn.title = `${group.label} · ${group.stateLabel}`;

    const dot = document.createElement("span");
    dot.className = `subagent-tab-dot is-${group.kind}`;
    dot.setAttribute("aria-hidden", "true");
    const labelEl = document.createElement("span");
    labelEl.className = "subagent-tab-label";
    labelEl.textContent = group.label;
    const stateEl = document.createElement("span");
    stateEl.className = "subagent-tab-state";
    stateEl.textContent = group.stateLabel;
    btn.appendChild(dot);
    btn.appendChild(labelEl);
    btn.appendChild(stateEl);
    els.subagentsTabs.appendChild(btn);
  });
  if (focusedId) {
    const refocus = Array.from(els.subagentsTabs.querySelectorAll("[data-subagent-id]"))
      .find((btn) => btn.dataset.subagentId === focusedId);
    if (refocus) refocus.focus();
  }

  const selected = groups.find((group) => group.id === state.selectedSubagentId) || null;
  renderSubagentDetail(selected);
}

export async function refreshSubagents() {
  if (!els.subagentsTabs) return;
  const seq = ++state.subagentsRequestSeq;
  if (state.subagentsAbort) state.subagentsAbort.abort();
  const controller = typeof AbortController === "function" ? new AbortController() : null;
  state.subagentsAbort = controller;
  try {
    const res = await fetch(
      `/sessions/${encodeURIComponent(getActiveSessionId())}/subagents`,
      controller ? { signal: controller.signal } : undefined
    );
    if (seq !== state.subagentsRequestSeq || !res.ok) return;
    const data = await res.json();
    if (seq !== state.subagentsRequestSeq) return;
    const knownIds = new Set(groupSubagents().map((group) => group.id));
    state.subagents = Array.isArray(data.subagents) ? data.subagents : [];
    state.liveSubagents = Array.isArray(data.live) ? data.live : [];
    renderSubagents();
    if (state.subagentAutoOpenPending && state.busy) {
      const groups = groupSubagents();
      const fresh = groups.find((group) => !knownIds.has(group.id))
        || groups.find((group) => group.kind === "running");
      if (fresh) {
        state.subagentAutoOpenPending = false;
        state.selectedSubagentId = fresh.id;
        renderSubagents();
        openPaneTab("subagents");
      }
    }
  } catch (_err) {
    // Ignore transient network errors and aborted superseded requests.
  } finally {
    if (state.subagentsAbort === controller) state.subagentsAbort = null;
  }
}
