// Single hx-sse bridge: server-driven discrete events + minimal chunk streaming bridge.

import { els, state, getActiveSessionId } from "./context.js";
import { showToast } from "./toast.js";
import {
  finalizeStreamingMessage, setTurnBusy, showThinking, ensureAssistantMessage,
  scheduleStreamingRender, addMessageActions, appendNotice
} from "./timeline.js";
import { upsertToolCard, finalizeRunningTools } from "./tools.js";
import { refreshBuffer } from "./buffer.js";
import { appendQualityOutput, handleQualityCompleted, resetQualityFailureDedup } from "./quality_actions.js";
import { refreshHistory } from "./sessions.js";
import { loadTranscriptPartial } from "./transcript.js";
import { renderApprovalCard, resolveApprovalCard, setPendingApprovals, trackApprovalEvent } from "./approvals.js";
import { handleSubagentSseEvent, refreshSubagents } from "./subagents.js";
import {
  handleGoalStarted, handleGoalProgress, handleGoalLedgerUpdated,
  handleGoalCompleted, handleGoalCancelled, handleGoalFailed,
  handleGoalBusEvent, refreshGoalStatus
} from "./goal.js";

const SUBAGENT_EVENTS = new Set([
  "subagent_started", "subagent_state_changed",
  "subagent_completed", "subagent_error_paused", "subagent_message_to_parent",
  "unit_state_changed", "subagent_budget_exhausted", "subagent_context_compacted",
  "subagent_auto_apply_failed", "subagent_question"
]);

const SUBAGENT_TOOLS = new Set([
  "invoke_subagent", "spawn_subagent", "start_subagent",
  "manage_subagents", "subagents_status", "subagent_list",
  "send_message", "msg_agent", "tell_subagent"
]);

function isSubagentTool(data) {
  return SUBAGENT_TOOLS.has(String((data && (data.tool || data.name)) || ""));
}

let lastChunkEndText = "";
let hasConnectedOnce = false;

function parsePayload(raw) {
  if (typeof raw !== "string") return raw || {};
  try {
    return JSON.parse(raw);
  } catch (_err) {
    return { text: raw };
  }
}

function isSseBridgeEvent(ev) {
  return Boolean(ev && ev.target && ev.target.id === "sse-bridge");
}

function isActiveSessionEvent(data) {
  const eventSessionId = data && data.session_id ? String(data.session_id) : getActiveSessionId();
  return !state.viewingSessionId || state.viewingSessionId === eventSessionId;
}

export function resetEventBridgeState() {
  lastChunkEndText = "";
  hasConnectedOnce = false;
}

export function disconnectEvents() {
  state.reconnectSyncSeq += 1;
  const bridge = document.getElementById("sse-bridge");
  const sse = bridge && bridge._htmx && bridge._htmx.sse;
  if (!sse) return;
  if (sse.reader && typeof sse.reader.cancel === "function") sse.reader.cancel();
  if (sse.abortController && typeof sse.abortController.abort === "function") sse.abortController.abort();
  if (typeof sse.delayCanceller === "function") sse.delayCanceller();
}

// Re-fetch pending approvals so cards cleared by transcript swap or missed offline return.
async function refreshPendingApprovals(activeSessionId, isStale) {
  try {
    const res = await fetch(`/sessions/${encodeURIComponent(activeSessionId)}/approvals`);
    if (isStale() || !res.ok) return;
    const data = await res.json();
    if (isStale()) return;
    const pending = Array.isArray(data.approvals) ? data.approvals : [];
    setPendingApprovals(activeSessionId, pending);
    pending.forEach((item) => renderApprovalCard(item));
  } catch (_err) {
    // Non-fatal; the next SSE event or reconnect will retry.
  }
}

// Re-sync live status and transcript after an hx-sse reconnect in case events were missed.
async function syncAfterReconnect({ isReconnect = false } = {}) {
  const seq = ++state.reconnectSyncSeq;
  const turnSeqAtStart = state.turnEventSeq;
  const chunkSeqAtStart = state.streamChunkSeq;
  const activeSessionId = getActiveSessionId();
  if (!activeSessionId) return;
  try {
    const res = await fetch(`/sessions/${encodeURIComponent(activeSessionId)}/status`);
    if (seq !== state.reconnectSyncSeq || !res.ok) return;
    const statusData = await res.json();
    if (seq !== state.reconnectSyncSeq || state.turnEventSeq !== turnSeqAtStart) return;
    setTurnBusy(Boolean(statusData.turn_active));
    refreshBuffer();
    document.dispatchEvent(new CustomEvent("rubik:refresh-buffer-recovery"));
    document.dispatchEvent(new CustomEvent("rubik:refresh-buffer-panel"));
    refreshSubagents();
    document.dispatchEvent(new CustomEvent("rubik:refresh-status"));
    refreshGoalStatus();
    const isViewingActive = !state.viewingSessionId || state.viewingSessionId === activeSessionId;
    if (!isReconnect || !isViewingActive) return;

    const isStale = () => seq !== state.reconnectSyncSeq
      || state.turnEventSeq !== turnSeqAtStart
      || state.streamChunkSeq !== chunkSeqAtStart
      || Boolean(state.viewingSessionId && state.viewingSessionId !== activeSessionId);
    // Only replace #timeline once the turn has settled so an active turn's
    // thinking indicator, optimistic prompt, and in-flight tool cards survive.
    if (!statusData.turn_active && state.streamChunkSeq === chunkSeqAtStart) {
      await loadTranscriptPartial(activeSessionId, { isStale, keepEmptyHero: true });
      if (!isStale()) refreshHistory();
    }
    if (!isStale()) await refreshPendingApprovals(activeSessionId, isStale);
  } catch (_err) {
    // Ignore transient errors; the next reconnect or poll will resync.
  }
}

function handleStreamChunk(data) {
  const text = data.text || data.content || data.delta || "";
  if (!text) return;
  // Bumped on every live chunk so a late hydrate snapshot is detectably stale.
  state.streamChunkSeq += 1;
  ensureAssistantMessage();
  state.currentAssistantText += text;
  scheduleStreamingRender();
}

function handleStreamChunkEnd() {
  finalizeStreamingMessage();
  if (state.currentAssistantEl) {
    addMessageActions(state.currentAssistantEl, state.currentAssistantText);
    lastChunkEndText = state.currentAssistantText;
  }
  state.currentAssistantEl = null;
  state.currentAssistantText = "";
}

function handleTurnEvent(eventName, data) {
  if (eventName === "turn_started") {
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
      data.goal_mode
        ? "Running autonomous goal"
        : data.autonomous
          ? "Handling background activity"
          : state.planOnly ? "Planning your request" : "Rubik is thinking"
    );
  } else if (eventName === "turn_completed") {
    state.turnEventSeq += 1;
    const fallbackOutput = typeof data.output === "string" ? data.output.trim() : "";
    if (!state.currentAssistantEl && fallbackOutput && fallbackOutput !== lastChunkEndText.trim()) {
      ensureAssistantMessage();
      state.currentAssistantText = data.output;
    }
    finalizeStreamingMessage();
    if (state.currentAssistantEl) addMessageActions(state.currentAssistantEl, state.currentAssistantText);
    state.currentAssistantEl = null;
    state.currentAssistantText = "";
    lastChunkEndText = "";
    finalizeRunningTools("done");
    setTurnBusy(false);
    refreshBuffer();
    document.dispatchEvent(new CustomEvent("rubik:refresh-buffer-recovery"));
    document.dispatchEvent(new CustomEvent("rubik:refresh-buffer-panel"));
    document.dispatchEvent(new CustomEvent("rubik:refresh-status"));
    refreshHistory();
  } else if (eventName === "turn_cancelled") {
    state.turnEventSeq += 1;
    finalizeStreamingMessage();
    state.currentAssistantEl = null;
    state.currentAssistantText = "";
    finalizeRunningTools("cancelled");
    setTurnBusy(false);
    appendNotice("Turn cancelled.", "warning");
    refreshBuffer();
    document.dispatchEvent(new CustomEvent("rubik:refresh-buffer-recovery"));
    document.dispatchEvent(new CustomEvent("rubik:refresh-buffer-panel"));
    document.dispatchEvent(new CustomEvent("rubik:refresh-status"));
  } else if (eventName === "turn_error") {
    state.turnEventSeq += 1;
    finalizeStreamingMessage();
    state.currentAssistantEl = null;
    state.currentAssistantText = "";
    finalizeRunningTools("error");
    setTurnBusy(false);
    appendNotice(data.message || data.error || "Turn failed.", "error");
    document.dispatchEvent(new CustomEvent("rubik:refresh-buffer-recovery"));
    document.dispatchEvent(new CustomEvent("rubik:refresh-status"));
  }
}

function handleGoalEvent(eventName, data) {
  if (eventName === "goal_started") handleGoalStarted(data);
  else if (eventName === "goal_progress") handleGoalProgress();
  else if (eventName === "goal_ledger_updated") handleGoalLedgerUpdated(data);
  else if (eventName === "goal_completed") handleGoalCompleted(data);
  else if (eventName === "goal_cancelled") handleGoalCancelled(data);
  else if (eventName === "goal_failed") handleGoalFailed(data);
  else if (eventName === "goal_finished" || eventName === "goal_suspended") handleGoalBusEvent(data, eventName);
}

function dispatchSseMessage(eventName, data) {
  if (eventName === "chunk") {
    handleStreamChunk(data);
  } else if (eventName === "chunk_end") {
    handleStreamChunkEnd();
  } else if (eventName === "tool_call") {
    upsertToolCard(data, false);
  } else if (eventName === "tool_result") {
    upsertToolCard(data, true);
    // Keep tool_result refresh as a zero-poll fallback for DeferredSpecs queued
    // before SpawnTransaction emits subagent_started.
    if (isSubagentTool(data)) refreshSubagents();
  } else if (eventName === "llm_retry") {
    const attempt = data.attempt ? ` (attempt ${data.attempt})` : "";
    appendNotice(`LLM retry${attempt}: ${data.reason || data.error || "retrying request"}`, "warning");
  } else if (eventName === "buffer_updated") {
    // ERB panels (#buffer-recovery, #diff-files-strip) refresh declaratively via hx-trigger.
    refreshBuffer();
  } else if (eventName === "quality_action_started") {
    resetQualityFailureDedup();
    state.qualityRunning = true;
  } else if (eventName === "quality_action_output") {
    appendQualityOutput(data.text);
  } else if (eventName === "quality_action_completed") {
    handleQualityCompleted(data);
  } else if (eventName === "approval_requested") {
    renderApprovalCard(data);
  } else if (eventName === "approval_resolved") {
    resolveApprovalCard(data);
  } else if (SUBAGENT_EVENTS.has(eventName)) {
    handleSubagentSseEvent(eventName, data);
  } else if (eventName.startsWith("goal_")) {
    handleGoalEvent(eventName, data);
  } else if (eventName.startsWith("turn_")) {
    handleTurnEvent(eventName, data);
  }
}

export function bindEvents() {
  if (bindEvents._bound) return;
  bindEvents._bound = true;

  document.addEventListener("htmx:sse:after:connection", (ev) => {
    if (!isSseBridgeEvent(ev)) return;
    if (els.sseStatus) {
      els.sseStatus.textContent = "Connected";
      els.sseStatus.className = "connection-badge status-connected";
    }
    const isReconnect = hasConnectedOnce || state.sseDisconnected;
    hasConnectedOnce = true;
    if (state.sseDisconnected) {
      state.sseDisconnected = false;
      showToast("Reconnected", "success");
    }
    syncAfterReconnect({ isReconnect });
  });

  document.addEventListener("htmx:sse:error", (ev) => {
    if (!isSseBridgeEvent(ev)) return;
    if (els.sseStatus) {
      els.sseStatus.textContent = "Reconnecting";
      els.sseStatus.className = "connection-badge status-connecting";
    }
    if (!state.sseDisconnected) {
      state.sseDisconnected = true;
      showToast("Connection lost — reconnecting…", "error");
    }
  });

  document.addEventListener("htmx:sse:close", (ev) => {
    if (!isSseBridgeEvent(ev)) return;
    lastChunkEndText = "";
  });

  document.addEventListener("htmx:sse:after:message", (ev) => {
    if (!isSseBridgeEvent(ev)) return;
    const msg = ev.detail && ev.detail.message;
    if (!msg || !msg.event) return;
    const data = parsePayload(msg.data);
    const eventName = String(msg.event);
    // Track pending approvals for the active session even while another
    // transcript is displayed, so parked approvals still block switching.
    if (eventName === "approval_requested" || eventName === "approval_resolved") {
      trackApprovalEvent(eventName, data);
    }
    if (!isActiveSessionEvent(data)) return;
    dispatchSseMessage(eventName, data);
  });
}
