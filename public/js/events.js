// Server-Sent Events wiring: turn lifecycle, tools, approvals, subagents.

import { els, state, getActiveSessionId } from "./context.js";
import { showToast } from "./toast.js";
import { finalizeStreamingMessage, setTurnBusy, showThinking, ensureAssistantMessage, scheduleStreamingRender, addMessageActions, appendNotice } from "./timeline.js";
import { upsertToolCard, finalizeRunningTools } from "./tools.js";
import { refreshBuffer } from "./buffer.js";
import { appendQualityOutput, handleQualityCompleted } from "./quality_actions.js";
import { refreshHistory } from "./sessions.js";
import { renderApprovalCard, resolveApprovalCard } from "./approvals.js";
import { subagentEventStatus, subagentEventSummary, renderSubagents, refreshSubagents } from "./subagents.js";
import { openPaneTab } from "./pane.js";
import {
  handleGoalStarted, handleGoalProgress, handleGoalLedgerUpdated,
  handleGoalCompleted, handleGoalCancelled, handleGoalFailed,
  handleGoalBusEvent, refreshGoalStatus
} from "./goal.js";

const SSE_RECONNECT_INITIAL_MS = 1000;
const SSE_RECONNECT_MAX_MS = 30000;

export function disconnectEvents() {
  state.reconnectSyncSeq += 1;
  if (state.sseReconnectTimer !== null) {
    window.clearTimeout(state.sseReconnectTimer);
    state.sseReconnectTimer = null;
  }
  if (state.eventSource) {
    state.eventSource.close();
    state.eventSource = null;
  }
}

// SSE only sends a ": connected" comment on open, so a dropped connection
// can hide a turn_completed/turn_cancelled event and leave state.busy stuck.
async function syncAfterReconnect() {
  const seq = ++state.reconnectSyncSeq;
  const turnSeqAtStart = state.turnEventSeq;
  try {
    const res = await fetch(`/sessions/${encodeURIComponent(getActiveSessionId())}/status`);
    if (seq !== state.reconnectSyncSeq) return;
    if (!res.ok) return;
    const statusData = await res.json();
    if (seq !== state.reconnectSyncSeq || state.turnEventSeq !== turnSeqAtStart) return;
    setTurnBusy(Boolean(statusData.turn_active));
    refreshBuffer();
    document.dispatchEvent(new CustomEvent("rubik:refresh-buffer-recovery"));
    refreshSubagents();
    document.dispatchEvent(new CustomEvent("rubik:refresh-status"));
    refreshGoalStatus();
  } catch (_err) {
    // Ignore transient errors; the next reconnect or poll will resync.
  }
}

export function connectEvents() {
  disconnectEvents();
  const source = new EventSource(`/sessions/${encodeURIComponent(getActiveSessionId())}/events`);
  state.eventSource = source;

  source.onopen = () => {
    state.sseReconnectDelay = SSE_RECONNECT_INITIAL_MS;
    els.sseStatus.textContent = "Connected";
    els.sseStatus.className = "connection-badge status-connected";
    if (state.sseDisconnected) {
      state.sseDisconnected = false;
      showToast("Reconnected", "success");
    }
    syncAfterReconnect();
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

  // The SSE stream always belongs to the active session; while previewing a
  // historical transcript, none of its events may mutate the preview UI.
  const isActiveSessionEvent = (data) => {
    const eventSessionId = data && data.session_id ? String(data.session_id) : getActiveSessionId();
    return !state.viewingSessionId || state.viewingSessionId === eventSessionId;
  };

  let lastChunkEndText = "";

  source.addEventListener("turn_started", (ev) => {
    const started = parseData(ev);
    if (!isActiveSessionEvent(started)) return;
    state.turnEventSeq += 1;
    finalizeStreamingMessage();
    state.diffAutoOpenPending = true;
    state.subagentAutoOpenPending = true;
    setTurnBusy(true);
    document.dispatchEvent(new CustomEvent("rubik:refresh-buffer-recovery"));
    document.dispatchEvent(new CustomEvent("rubik:refresh-status"));
    state.currentAssistantEl = null;
    state.currentAssistantText = "";
    lastChunkEndText = "";
    showThinking(
      started.goal_mode
        ? "Running autonomous goal"
        : started.autonomous
          ? "Handling background activity"
          : state.planOnly ? "Planning your request" : "Rubik is thinking"
    );
  });

  source.addEventListener("chunk", (ev) => {
    const data = parseData(ev);
    if (!isActiveSessionEvent(data)) return;
    const text = data.text || data.content || data.delta || "";
    if (!text) return;
    // Bumped on every live chunk so a late hydrate snapshot is detectably stale.
    state.streamChunkSeq += 1;
    ensureAssistantMessage();
    state.currentAssistantText += text;
    scheduleStreamingRender();
  });

  source.addEventListener("chunk_end", (ev) => {
    if (!isActiveSessionEvent(parseData(ev))) return;
    finalizeStreamingMessage();
    if (state.currentAssistantEl) {
      addMessageActions(state.currentAssistantEl, state.currentAssistantText);
      lastChunkEndText = state.currentAssistantText;
    }
    state.currentAssistantEl = null;
    state.currentAssistantText = "";
  });

  source.addEventListener("tool_call", (ev) => {
    const data = parseData(ev);
    if (!isActiveSessionEvent(data)) return;
    upsertToolCard(data, false);
  });

  source.addEventListener("tool_result", (ev) => {
    const data = parseData(ev);
    if (!isActiveSessionEvent(data)) return;
    upsertToolCard(data, true);
  });

  source.addEventListener("llm_retry", (ev) => {
    const data = parseData(ev);
    if (!isActiveSessionEvent(data)) return;
    const attempt = data.attempt ? ` (attempt ${data.attempt})` : "";
    appendNotice(`LLM retry${attempt}: ${data.reason || data.error || "retrying request"}`, "warning");
  });

  source.addEventListener("turn_completed", (ev) => {
    const data = parseData(ev);
    if (!isActiveSessionEvent(data)) return;
    state.turnEventSeq += 1;
    const fallbackOutput = typeof data.output === "string" ? data.output.trim() : "";
    if (!state.currentAssistantEl && fallbackOutput && fallbackOutput !== lastChunkEndText.trim()) {
      ensureAssistantMessage();
      state.currentAssistantText = data.output;
    }
    finalizeStreamingMessage();
    if (state.currentAssistantEl) {
      addMessageActions(state.currentAssistantEl, state.currentAssistantText);
    }
    state.currentAssistantEl = null;
    state.currentAssistantText = "";
    lastChunkEndText = "";
    finalizeRunningTools("done");
    setTurnBusy(false);
    refreshBuffer();
    document.dispatchEvent(new CustomEvent("rubik:refresh-buffer-recovery"));
    document.dispatchEvent(new CustomEvent("rubik:refresh-status"));
    refreshHistory();
  });

  source.addEventListener("turn_cancelled", (ev) => {
    if (!isActiveSessionEvent(parseData(ev))) return;
    state.turnEventSeq += 1;
    finalizeStreamingMessage();
    state.currentAssistantEl = null;
    state.currentAssistantText = "";
    finalizeRunningTools("cancelled");
    setTurnBusy(false);
    appendNotice("Turn cancelled.", "warning");
    refreshBuffer();
    document.dispatchEvent(new CustomEvent("rubik:refresh-buffer-recovery"));
    document.dispatchEvent(new CustomEvent("rubik:refresh-status"));
  });

  source.addEventListener("turn_error", (ev) => {
    const data = parseData(ev);
    if (!isActiveSessionEvent(data)) return;
    state.turnEventSeq += 1;
    finalizeStreamingMessage();
    state.currentAssistantEl = null;
    state.currentAssistantText = "";
    finalizeRunningTools("error");
    setTurnBusy(false);
    appendNotice(data.message || data.error || "Turn failed.", "error");
    document.dispatchEvent(new CustomEvent("rubik:refresh-buffer-recovery"));
    document.dispatchEvent(new CustomEvent("rubik:refresh-status"));
  });

  source.addEventListener("buffer_updated", (ev) => {
    if (!isActiveSessionEvent(parseData(ev))) return;
    refreshBuffer();
    document.dispatchEvent(new CustomEvent("rubik:refresh-buffer-recovery"));
  });

  source.addEventListener("quality_action_started", (ev) => {
    const data = parseData(ev);
    if (!isActiveSessionEvent(data)) return;
    state.qualityRunning = true;
  });

  source.addEventListener("quality_action_output", (ev) => {
    const data = parseData(ev);
    if (!isActiveSessionEvent(data)) return;
    appendQualityOutput(data.text);
  });

  source.addEventListener("quality_action_completed", (ev) => {
    const data = parseData(ev);
    if (!isActiveSessionEvent(data)) return;
    handleQualityCompleted(data);
  });

  source.addEventListener("approval_requested", (ev) => {
    const data = parseData(ev);
    if (!isActiveSessionEvent(data)) return;
    renderApprovalCard(data);
  });

  source.addEventListener("approval_resolved", (ev) => {
    const data = parseData(ev);
    if (!isActiveSessionEvent(data)) return;
    resolveApprovalCard(data);
  });

  const handleSubagentEvent = (eventName) => (ev) => {
    const data = parseData(ev);
    if (!isActiveSessionEvent(data)) return;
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

  const handleGoalBus = (eventName) => (ev) => {
    const data = parseData(ev);
    if (!isActiveSessionEvent(data)) return;
    handleGoalBusEvent(data, eventName);
  };

  source.addEventListener("goal_started", (ev) => {
    const data = parseData(ev);
    if (!isActiveSessionEvent(data)) return;
    handleGoalStarted(data);
  });
  source.addEventListener("goal_progress", (ev) => {
    const data = parseData(ev);
    if (!isActiveSessionEvent(data)) return;
    handleGoalProgress(data);
  });
  source.addEventListener("goal_ledger_updated", (ev) => {
    const data = parseData(ev);
    if (!isActiveSessionEvent(data)) return;
    handleGoalLedgerUpdated(data);
  });
  source.addEventListener("goal_completed", (ev) => {
    const data = parseData(ev);
    if (!isActiveSessionEvent(data)) return;
    handleGoalCompleted(data);
  });
  source.addEventListener("goal_cancelled", (ev) => {
    const data = parseData(ev);
    if (!isActiveSessionEvent(data)) return;
    handleGoalCancelled(data);
  });
  source.addEventListener("goal_failed", (ev) => {
    const data = parseData(ev);
    if (!isActiveSessionEvent(data)) return;
    handleGoalFailed(data);
  });
  source.addEventListener("goal_finished", handleGoalBus("goal_finished"));
  source.addEventListener("goal_suspended", handleGoalBus("goal_suspended"));
}
