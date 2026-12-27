// Server-Sent Events wiring: turn lifecycle, tools, approvals, subagents.

import { els, state, sessionId } from "./context.js";
import { showToast } from "./toast.js";
import { flushStreamingRender, setTurnBusy, showThinking, ensureAssistantMessage, scheduleStreamingRender, addMessageActions, appendNotice } from "./timeline.js";
import { upsertToolCard, finalizeRunningTools } from "./tools.js";
import { refreshBuffer } from "./buffer.js";
import { refreshHistory } from "./sessions.js";
import { renderApprovalCard, resolveApprovalCard } from "./approvals.js";
import { subagentEventStatus, subagentEventSummary, renderSubagents, refreshSubagents } from "./subagents.js";
import { openPaneTab } from "./pane.js";

const SSE_RECONNECT_INITIAL_MS = 1000;
const SSE_RECONNECT_MAX_MS = 30000;

export function disconnectEvents() {
  if (state.sseReconnectTimer !== null) {
    window.clearTimeout(state.sseReconnectTimer);
    state.sseReconnectTimer = null;
  }
  if (state.eventSource) {
    state.eventSource.close();
    state.eventSource = null;
  }
}

export function connectEvents() {
  disconnectEvents();
  const source = new EventSource(`/sessions/${encodeURIComponent(sessionId)}/events`);
  state.eventSource = source;

  source.onopen = () => {
    state.sseReconnectDelay = SSE_RECONNECT_INITIAL_MS;
    els.sseStatus.textContent = "Connected";
    els.sseStatus.className = "connection-badge status-connected";
    if (state.sseDisconnected) {
      state.sseDisconnected = false;
      showToast("Reconnected", "success");
    }
  };

  source.onerror = () => {
    const closed = source.readyState === EventSource.CLOSED;
    els.sseStatus.textContent = "Reconnecting";
    els.sseStatus.className = `connection-badge ${closed ? "status-error" : "status-connecting"}`;
    if (!state.sseDisconnected) {
      state.sseDisconnected = true;
      showToast("Connection lost — reconnecting…", "error");
    }
    if (closed) {
      source.close();
      if (state.eventSource === source) state.eventSource = null;
      if (state.sseReconnectTimer === null) {
        const delay = state.sseReconnectDelay || SSE_RECONNECT_INITIAL_MS;
        state.sseReconnectDelay = Math.min(delay * 2, SSE_RECONNECT_MAX_MS);
        state.sseReconnectTimer = window.setTimeout(() => {
          state.sseReconnectTimer = null;
          connectEvents();
        }, delay);
      }
    }
  };

  const parseData = (ev) => {
    try {
      return JSON.parse(ev.data);
    } catch (_err) {
      return { text: ev.data };
    }
  };

  source.addEventListener("turn_started", (ev) => {
    const started = parseData(ev);
    flushStreamingRender();
    state.diffAutoOpenPending = true;
    state.subagentAutoOpenPending = true;
    setTurnBusy(true);
    state.currentAssistantEl = null;
    state.currentAssistantText = "";
    showThinking(
      started.autonomous
        ? "Handling background activity"
        : state.planOnly ? "Planning your request" : "Rubik is thinking"
    );
  });

  source.addEventListener("chunk", (ev) => {
    const data = parseData(ev);
    const text = data.text || data.content || data.delta || "";
    if (!text) return;
    ensureAssistantMessage();
    state.currentAssistantText += text;
    scheduleStreamingRender();
  });

  source.addEventListener("chunk_end", () => {
    flushStreamingRender();
    if (state.currentAssistantEl) {
      addMessageActions(state.currentAssistantEl, state.currentAssistantText);
    }
    state.currentAssistantEl = null;
    state.currentAssistantText = "";
  });

  source.addEventListener("tool_call", (ev) => {
    upsertToolCard(parseData(ev), false);
  });

  source.addEventListener("tool_result", (ev) => {
    upsertToolCard(parseData(ev), true);
  });

  source.addEventListener("llm_retry", (ev) => {
    const data = parseData(ev);
    const attempt = data.attempt ? ` (attempt ${data.attempt})` : "";
    appendNotice(`LLM retry${attempt}: ${data.reason || data.error || "retrying request"}`, "warning");
  });

  source.addEventListener("turn_completed", () => {
    flushStreamingRender();
    if (state.currentAssistantEl) {
      addMessageActions(state.currentAssistantEl, state.currentAssistantText);
    }
    state.currentAssistantEl = null;
    state.currentAssistantText = "";
    finalizeRunningTools("done");
    setTurnBusy(false);
    refreshBuffer();
    refreshHistory();
  });

  source.addEventListener("turn_cancelled", () => {
    flushStreamingRender();
    state.currentAssistantEl = null;
    state.currentAssistantText = "";
    finalizeRunningTools("cancelled");
    setTurnBusy(false);
    appendNotice("Turn cancelled.", "warning");
    refreshBuffer();
  });

  source.addEventListener("turn_error", (ev) => {
    const data = parseData(ev);
    flushStreamingRender();
    state.currentAssistantEl = null;
    state.currentAssistantText = "";
    finalizeRunningTools("error");
    setTurnBusy(false);
    appendNotice(data.message || data.error || "Turn failed.", "error");
  });

  source.addEventListener("buffer_updated", () => {
    refreshBuffer();
  });

  source.addEventListener("approval_requested", (ev) => {
    renderApprovalCard(parseData(ev));
  });

  source.addEventListener("approval_resolved", (ev) => {
    resolveApprovalCard(parseData(ev));
  });

  const handleSubagentEvent = (eventName) => (ev) => {
    const data = parseData(ev);
    const id = data.subagent_id || data.unit_id || data.agent_id || data.id || data.sender_id || data.name || null;
    const entry = {
      id: id ? String(id) : null,
      event: eventName,
      status: subagentEventStatus(data, eventName),
      summary: subagentEventSummary(data, eventName),
      payload: data,
      timestamp: new Date().toISOString()
    };
    const isNewGroup = entry.id && !state.subagents.some((item) => item.id === entry.id)
      && !state.liveSubagents.some((item) => String(item.id) === entry.id);
    state.subagents.push(entry);
    if (state.subagents.length > 100) {
      state.subagents.splice(0, state.subagents.length - 100);
    }
    renderSubagents();
    refreshSubagents();
    const isActivation = eventName === "unit_state_changed"
      && (entry.status === "active" || entry.status === "running");
    if (state.subagentAutoOpenPending && state.busy && (isActivation || isNewGroup)) {
      state.subagentAutoOpenPending = false;
      if (entry.id) state.selectedSubagentId = entry.id;
      openPaneTab("subagents");
    }
  };

  source.addEventListener("subagent_completed", handleSubagentEvent("subagent_completed"));
  source.addEventListener("subagent_error_paused", handleSubagentEvent("subagent_error_paused"));
  source.addEventListener("subagent_message_to_parent", handleSubagentEvent("subagent_message_to_parent"));
  source.addEventListener("unit_state_changed", handleSubagentEvent("unit_state_changed"));
  source.addEventListener("subagent_budget_exhausted", handleSubagentEvent("subagent_budget_exhausted"));
  source.addEventListener("subagent_context_compacted", handleSubagentEvent("subagent_context_compacted"));
  source.addEventListener("subagent_auto_apply_failed", handleSubagentEvent("subagent_auto_apply_failed"));
  source.addEventListener("subagent_question", handleSubagentEvent("subagent_question"));
}
