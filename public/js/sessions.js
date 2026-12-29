// Session lifecycle: hydrate, view/resume transcripts, new/delete, history list.

import { els, state, getActiveSessionId } from "./context.js";
import { escapeHtml, TRASH_ICON, relativeTime, historyGroupLabel, historyEntryLabel } from "./util.js";
import { apiPost, apiDelete } from "./api.js";
import { showToast } from "./toast.js";
import { setTurnBusy, showTranscriptLoading, hideTranscriptLoading, appendNotice } from "./timeline.js";
import { renderTranscriptMessages, restoreEmptyHeroIfTimelineEmpty } from "./transcript.js";
import { renderApprovalCard } from "./approvals.js";
import { closeMobileSidebar } from "./sidebar.js";

export async function hydrateActiveSession() {
  // Same sequence guard as syncAfterReconnect: if an SSE turn/chunk
  // arrived while the fetches were in flight, this snapshot is stale
  // and must not overwrite the live DOM (renderTranscriptMessages
  // clears the timeline, which would drop those chunks).
  const requestId = ++state.hydrateRequestId;
  const turnSeqAtStart = state.turnEventSeq;
  const chunkSeqAtStart = state.streamChunkSeq;
  const isStale = () => requestId !== state.hydrateRequestId
    || state.turnEventSeq !== turnSeqAtStart
    || state.streamChunkSeq !== chunkSeqAtStart;
  try {
    const activeSessionId = getActiveSessionId();
    const [statusRes, transcriptRes, approvalsRes] = await Promise.all([
      fetch(`/sessions/${encodeURIComponent(activeSessionId)}/status`),
      fetch(`/sessions/${encodeURIComponent(activeSessionId)}/transcript`),
      fetch(`/sessions/${encodeURIComponent(activeSessionId)}/approvals`)
    ]);
    if (isStale()) return;

    if (statusRes.ok) {
      const statusData = await statusRes.json();
      if (isStale()) return;
      if (statusData.turn_active) setTurnBusy(true);
    }

    if (transcriptRes.ok) {
      const tData = await transcriptRes.json();
      if (isStale()) return;
      const msgs = Array.isArray(tData.messages) ? tData.messages : [];
      if (msgs.some((m) => (m.role === "user" || m.role === "assistant") && (m.content || "").trim())) {
        renderTranscriptMessages(msgs);
      }
    }

    if (approvalsRes.ok) {
      const aData = await approvalsRes.json();
      if (isStale()) return;
      const pending = Array.isArray(aData.approvals) ? aData.approvals : [];
      pending.forEach((item) => renderApprovalCard(item));
    }
  } catch (_err) {
    // Non-fatal on initial boot.
  }
}

export async function viewTranscript(targetSessionId) {
  if (state.busy) {
    showToast("Wait for the current reply to finish first", "warning");
    return;
  }
  const requestId = ++state.transcriptRequestId;
  showTranscriptLoading();
  closeMobileSidebar();
  try {
    const res = await fetch(`/sessions/${encodeURIComponent(targetSessionId)}/transcript`);
    if (requestId !== state.transcriptRequestId) return;
    if (!res.ok) {
      hideTranscriptLoading();
      restoreEmptyHeroIfTimelineEmpty();
      showToast(`Failed to load transcript for ${targetSessionId}`, "error");
      return;
    }
    const data = await res.json();
    if (requestId !== state.transcriptRequestId) return;
    hideTranscriptLoading();
    state.hasCustomTitle = false;
    state.viewingSessionId = targetSessionId;
    renderTranscriptMessages(Array.isArray(data.messages) ? data.messages : []);
    renderHistoryList();
    if (targetSessionId !== getActiveSessionId()) {
      appendNotice(`Previewing read-only transcript (${targetSessionId}). Click Resume in the sidebar to continue it.`, "warning");
    }
    closeMobileSidebar();
  } catch (_err) {
    if (requestId !== state.transcriptRequestId) return;
    hideTranscriptLoading();
    restoreEmptyHeroIfTimelineEmpty();
    showToast("Network error loading transcript", "error");
  }
}

export async function resumeSession(sourceSessionId) {
  const res = await apiPost(`/sessions/${encodeURIComponent(sourceSessionId)}/resume`, {
    activate: true
  });
  if (!res.ok) {
    showToast(res.data.error || `Failed to resume session`, "error");
    return;
  }
  window.location.reload();
}

const CONFIRM_TIMEOUT_MS = 8000;

let confirmAnnounceTimer = null;

// Two-step destructive actions change a button label/title, which screen
// readers don't announce on their own — push the change through the shared
// aria-live region so the confirmation state is actually heard.
function announceConfirmation(message) {
  const liveRegion = els.confirmLiveRegion || document.getElementById("confirm-live-region");
  if (!liveRegion) return;
  if (confirmAnnounceTimer !== null) window.clearTimeout(confirmAnnounceTimer);
  liveRegion.textContent = "";
  confirmAnnounceTimer = window.setTimeout(() => {
    confirmAnnounceTimer = null;
    liveRegion.textContent = message;
  }, 50);
}

function resetDeleteConfirm(btn) {
  if (!btn) return;
  if (btn._confirmTimer) {
    clearTimeout(btn._confirmTimer);
    btn._confirmTimer = null;
  }
  delete btn.dataset.confirming;
  btn.classList.remove("confirming");
  btn.title = "Delete conversation";
  const name = btn.getAttribute("data-conversation-label");
  btn.setAttribute("aria-label", name ? `Delete conversation: ${name}` : "Delete conversation");
}

export function resetNewSessionConfirm() {
  const btn = els.btnNewSession;
  if (!btn) return;
  if (btn._confirmTimer) {
    clearTimeout(btn._confirmTimer);
    btn._confirmTimer = null;
  }
  delete btn.dataset.confirming;
  btn.classList.remove("confirming");
  const label = btn.querySelector("span");
  if (label) label.textContent = "New conversation";
}

export async function createNewSession() {
  if (state.busy) return;
  if (state.dirtyFiles.length > 0 && els.btnNewSession && !els.btnNewSession.dataset.confirming) {
    const btn = els.btnNewSession;
    btn.dataset.confirming = "true";
    btn.classList.add("confirming");
    const label = btn.querySelector("span");
    if (label) label.textContent = "Discard changes & start new?";
    announceConfirmation("Unsaved changes will be discarded. Activate New conversation again to discard changes and start a new conversation.");
    if (btn._confirmTimer) clearTimeout(btn._confirmTimer);
    btn._confirmTimer = window.setTimeout(resetNewSessionConfirm, CONFIRM_TIMEOUT_MS);
    return;
  }
  resetNewSessionConfirm();
  if (els.btnNewSession) els.btnNewSession.disabled = true;
  const res = await apiPost("/sessions", {});
  if (!res.ok) {
    if (els.btnNewSession) els.btnNewSession.disabled = false;
    showToast(res.data.error || "Could not start new conversation", "error");
    return;
  }
  window.location.reload();
}

export async function deleteHistorySession(entryId, btn) {
  if (btn.disabled) return;
  if (btn.dataset.confirming) {
    resetDeleteConfirm(btn);
    btn.disabled = true;
    const res = await apiDelete(`/sessions/${encodeURIComponent(entryId)}`);
    if (!res.ok) {
      btn.disabled = false;
      showToast(res.data.error || "Could not delete conversation", "error");
      return;
    }
    showToast("Conversation deleted", "info");
    if (entryId === getActiveSessionId() || entryId === state.viewingSessionId) {
      window.location.reload();
      return;
    }
    refreshHistory();
    return;
  }
  if (btn._confirmTimer) {
    clearTimeout(btn._confirmTimer);
    btn._confirmTimer = null;
  }
  btn.dataset.confirming = "true";
  btn.classList.add("confirming");
  const name = btn.getAttribute("data-conversation-label");
  btn.setAttribute("aria-label",
    name ? `Confirm delete conversation: ${name}` : "Confirm delete conversation");
  announceConfirmation(
    name
      ? `Confirm deletion of conversation ${name}. Activate the delete button again to delete it permanently.`
      : "Confirm deletion. Activate the delete button again to delete this conversation permanently."
  );
  btn._confirmTimer = window.setTimeout(() => resetDeleteConfirm(btn), CONFIRM_TIMEOUT_MS);
}

let lastHistoryAnnouncement = null;
let historyAnnounceTimer = null;

function announceHistoryResults(count, query) {
  const liveRegion = els.historyResults || document.getElementById("history-results-live");
  if (!liveRegion) return;
  const message = query
    ? (count === 1 ? "1 conversation matches your search" : `${count} conversations match your search`)
    : (count === 1 ? "1 conversation in history" : `${count} conversations in history`);
  if (message === lastHistoryAnnouncement) return;
  lastHistoryAnnouncement = message;
  if (historyAnnounceTimer !== null) window.clearTimeout(historyAnnounceTimer);
  liveRegion.textContent = "";
  historyAnnounceTimer = window.setTimeout(() => {
    historyAnnounceTimer = null;
    liveRegion.textContent = message;
  }, 50);
}

export function renderHistoryList() {
  if (!els.historyList) return;
  const query = state.historyQuery.trim().toLowerCase();
  const sessions = state.allSessions.filter((entry) => {
    if (!query) return true;
    return historyEntryLabel(entry).toLowerCase().includes(query);
  });

  els.historyList.innerHTML = "";
  announceHistoryResults(sessions.length, query);
  if (sessions.length === 0) {
    const li = document.createElement("li");
    li.className = "list-empty";
    li.textContent = query ? "No matching conversations" : "No past conversations";
    els.historyList.appendChild(li);
    return;
  }

  let currentGroup = null;
  sessions.forEach((entry) => {
    const stamp = entry.mtime || entry.created_at || "";
    const group = historyGroupLabel(stamp);
    if (group !== currentGroup) {
      currentGroup = group;
      const labelLi = document.createElement("li");
      labelLi.className = "history-group-label";
      labelLi.textContent = group;
      els.historyList.appendChild(labelLi);
    }

    const li = document.createElement("li");
    const activeSessionId = getActiveSessionId();
    const isViewing = entry.id === (state.viewingSessionId || activeSessionId);
    const isPageSession = entry.id === activeSessionId;
    li.className = `history-item${isViewing ? " is-active" : ""}`;
    const label = historyEntryLabel(entry);
    const meta = relativeTime(stamp);
    li.innerHTML = `
      <button type="button" class="history-link" title="${escapeHtml(label)}">
        <span class="history-preview">${escapeHtml(label)}</span>
        ${meta ? `<span class="history-meta">${escapeHtml(meta)}</span>` : ""}
      </button>
      <span class="history-item-actions">
        ${isPageSession ? '<span class="active-dot" title="Active session"></span>' : '<button type="button" class="btn btn-ghost btn-xs history-resume" title="Resume this conversation">Resume</button>'}
        <button type="button" class="btn-icon btn-icon-xs history-delete" title="Delete conversation" aria-label="Delete conversation">${TRASH_ICON}</button>
      </span>
    `;
    const linkBtn = li.querySelector(".history-link");
    if (isViewing) linkBtn.setAttribute("aria-current", "page");
    linkBtn.disabled = state.busy === true;
    linkBtn.addEventListener("click", () => viewTranscript(entry.id));
    const resumeBtn = li.querySelector(".history-resume");
    if (resumeBtn) resumeBtn.setAttribute("aria-label", `Resume conversation: ${label}`);
    if (resumeBtn) {
      resumeBtn.disabled = state.busy === true;
      resumeBtn.addEventListener("click", (ev) => {
        ev.stopPropagation();
        resumeSession(entry.id);
      });
    }
    const deleteBtn = li.querySelector(".history-delete");
    if (deleteBtn) {
      deleteBtn.setAttribute("aria-label", `Delete conversation: ${label}`);
      deleteBtn.setAttribute("data-conversation-label", label);
    }
    if (deleteBtn) {
      deleteBtn.addEventListener("click", (ev) => {
        ev.stopPropagation();
        deleteHistorySession(entry.id, deleteBtn);
      });
    }
    els.historyList.appendChild(li);
  });
}

export async function refreshHistory() {
  if (!els.historyList) return;
  try {
    const res = await fetch("/sessions");
    if (!res.ok) return;
    const data = await res.json();
    state.allSessions = Array.isArray(data.sessions) ? data.sessions : [];
    renderHistoryList();
  } catch (_err) {
    // Ignore transient network errors.
  }
}

export function bindSessions() {
  if (bindSessions._bound) return;
  bindSessions._bound = true;
  if (els.historySearch) {
    els.historySearch.addEventListener("input", () => {
      state.historyQuery = els.historySearch.value;
      if (state.historySearchTimer !== null) window.clearTimeout(state.historySearchTimer);
      state.historySearchTimer = window.setTimeout(() => {
        state.historySearchTimer = null;
        renderHistoryList();
      }, 120);
    });
  }
}
