// Session lifecycle: hydrate, transcript preview, htmx-driven history & confirm guards.

import { els, state, getActiveSessionId } from "./context.js";
import { showToast, announceConfirmation, resetConfirmAnnouncement } from "./toast.js";
import { setTurnBusy, showTranscriptLoading, hideTranscriptLoading } from "./timeline.js";
import { loadTranscriptPartial, restoreEmptyHeroIfTimelineEmpty } from "./transcript.js";
import { renderApprovalCard, setPendingApprovals } from "./approvals.js";
import { closeMobileSidebar } from "./sidebar.js";

const CONFIRM_TIMEOUT_MS = 8000;

// Parked work stays inside its conversation: subagents/tasks keep running
// invisibly and pending approvals keep waiting. Busy sessions are protected
// from the 16-session LRU eviction limit (#93); staged changes belong to the
// parked conversation's buffer and are never discarded by switching.
const PARKED_WORK_WARNING =
  "Parked subagents and tasks keep running in the background, out of sight; pending approvals keep waiting. " +
  "Busy conversations are protected from the 16-session eviction limit (only idle ones are evicted); " +
  "deleting this conversation cancels its parked work. Staged changes stay with this conversation.";

export async function hydrateActiveSession() {
  const requestId = ++state.hydrateRequestId;
  const turnSeqAtStart = state.turnEventSeq;
  const chunkSeqAtStart = state.streamChunkSeq;
  const isStale = () => requestId !== state.hydrateRequestId
    || state.turnEventSeq !== turnSeqAtStart
    || state.streamChunkSeq !== chunkSeqAtStart;
  try {
    const activeSessionId = getActiveSessionId();
    const [statusRes, approvalsRes] = await Promise.all([
      fetch(`/sessions/${encodeURIComponent(activeSessionId)}/status`),
      fetch(`/sessions/${encodeURIComponent(activeSessionId)}/approvals`)
    ]);
    if (isStale()) return;

    if (statusRes.ok) {
      const statusData = await statusRes.json();
      if (isStale()) return;
      if (statusData.turn_active) setTurnBusy(true);
    }

    await loadTranscriptPartial(activeSessionId, { isStale, keepEmptyHero: true });
    if (isStale()) return;

    if (approvalsRes.ok) {
      const aData = await approvalsRes.json();
      if (isStale()) return;
      const pending = Array.isArray(aData.approvals) ? aData.approvals : [];
      setPendingApprovals(activeSessionId, pending);
      pending.forEach((item) => renderApprovalCard(item));
    }
  } catch (_err) {
    // Non-fatal on initial boot.
  }
}

export function setViewingSessionId(targetSessionId) {
  state.viewingSessionId = targetSessionId || null;
  const hidden = document.getElementById("history-viewing-id");
  if (hidden) hidden.value = targetSessionId || getActiveSessionId();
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
    const loaded = await loadTranscriptPartial(targetSessionId, {
      isStale: () => requestId !== state.transcriptRequestId
    });
    if (requestId !== state.transcriptRequestId) return;
    if (!loaded) {
      hideTranscriptLoading();
      restoreEmptyHeroIfTimelineEmpty();
      showToast(`Failed to load transcript for ${targetSessionId}`, "error");
      return;
    }
    setViewingSessionId(targetSessionId);
    refreshHistory();
    closeMobileSidebar();
  } catch (_err) {
    if (requestId !== state.transcriptRequestId) return;
    hideTranscriptLoading();
    restoreEmptyHeroIfTimelineEmpty();
    showToast("Network error loading transcript", "error");
  }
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

function resetNewSessionConfirmButton(btn) {
  if (!btn) return;
  if (btn._confirmTimer) {
    clearTimeout(btn._confirmTimer);
    btn._confirmTimer = null;
  }
  delete btn.dataset.confirming;
  delete btn.dataset.confirmKind;
  btn.classList.remove("confirming");
  if (btn.id === "btn-new-session") {
    const label = btn.querySelector("span");
    if (label) label.textContent = "New conversation";
  } else if (btn.classList.contains("history-resume")) {
    btn.textContent = "Resume";
    const name = btn.getAttribute("data-conversation-label");
    btn.setAttribute("aria-label", name ? `Resume conversation: ${name}` : "Resume conversation");
  }
}

export function resetNewSessionConfirm() {
  resetNewSessionConfirmButton(document.getElementById("btn-new-session") || els.btnNewSession);
}

// A buffer refresh can arrive while a running-work arm is active; only the
// staged-changes arm depends on the buffer being clean.
export function resetDirtyNewSessionConfirm() {
  const btn = document.getElementById("btn-new-session") || els.btnNewSession;
  if (btn && btn.dataset.confirmKind === "dirty") resetNewSessionConfirmButton(btn);
}

function armNewSessionConfirm(btn) {
  btn.dataset.confirming = "true";
  btn.dataset.confirmKind = "dirty";
  btn.classList.add("confirming");
  const label = btn.querySelector("span");
  if (label) label.textContent = "Leave staged changes & start new?";
  announceConfirmation("Staged changes stay with this conversation. Activate New conversation again to start a new conversation.");
  if (btn._confirmTimer) clearTimeout(btn._confirmTimer);
  btn._confirmTimer = window.setTimeout(resetNewSessionConfirm, CONFIRM_TIMEOUT_MS);
}

function armRunningWorkConfirm(btn, actionLabel) {
  btn.dataset.confirming = "true";
  btn.dataset.confirmKind = "running";
  btn.classList.add("confirming");
  if (btn.id === "btn-new-session") {
    const label = btn.querySelector("span");
    if (label) label.textContent = "Leave running & start new?";
  } else {
    btn.textContent = "Park & switch?";
    const name = btn.getAttribute("data-conversation-label");
    btn.setAttribute("aria-label", name ? `Confirm switch to conversation: ${name}` : "Confirm switch to conversation");
  }
  showToast(PARKED_WORK_WARNING, "warning");
  announceConfirmation(`Activate ${actionLabel} again to switch.`);
  if (btn._confirmTimer) clearTimeout(btn._confirmTimer);
  btn._confirmTimer = window.setTimeout(() => resetNewSessionConfirmButton(btn), CONFIRM_TIMEOUT_MS);
}

function hasRunningWork() {
  const pending = state.pendingApprovals.get(getActiveSessionId());
  return state.runningSubagents > 0 || state.runningTasks > 0 || Boolean(pending && pending.size > 0);
}

function armDeleteConfirm(btn) {
  if (btn._confirmTimer) clearTimeout(btn._confirmTimer);
  btn.dataset.confirming = "true";
  btn.classList.add("confirming");
  const name = btn.getAttribute("data-conversation-label");
  btn.setAttribute("aria-label", name ? `Confirm delete conversation: ${name}` : "Confirm delete conversation");
  announceConfirmation(
    name
      ? `Confirm deletion of conversation ${name}. Activate the delete button again to delete it permanently.`
      : "Confirm deletion. Activate the delete button again to delete this conversation permanently."
  );
  btn._confirmTimer = window.setTimeout(() => resetDeleteConfirm(btn), CONFIRM_TIMEOUT_MS);
}

export function createNewSession() {
  const btn = document.getElementById("btn-new-session");
  if (state.busy || !btn) return;
  btn.click();
}

export function refreshHistory() {
  document.dispatchEvent(new CustomEvent("rubik:refresh-history"));
}

export function resetConfirmTimers() {
  resetConfirmAnnouncement();
  resetNewSessionConfirm();
  document.querySelectorAll("[data-confirm-switch='true']").forEach(resetNewSessionConfirmButton);
  document.querySelectorAll("[data-confirm-delete='true']").forEach(resetDeleteConfirm);
}

export function bindSessions() {
  if (els.historyList && els.historyList.dataset.rubikBound !== "true") {
    els.historyList.dataset.rubikBound = "true";
    els.historyList.addEventListener("click", (ev) => {
      const linkBtn = ev.target.closest(".history-link");
      if (!linkBtn || linkBtn.disabled) return;
      const targetId = linkBtn.dataset.sessionId;
      if (targetId) viewTranscript(targetId);
    });
  }

  if (bindSessions._docBound) return;
  bindSessions._docBound = true;

  document.addEventListener("htmx:before:request", (ev) => {
    const src = ev && ev.detail && ev.detail.ctx && ev.detail.ctx.sourceElement;
    if (!src) return;
    if (src.id === "btn-new-session") {
      if (state.busy) {
        ev.preventDefault();
        return;
      }
      if (!src.dataset.confirming) {
        if (hasRunningWork()) {
          ev.preventDefault();
          armRunningWorkConfirm(src, "Leave running & start new");
          return;
        }
        if (state.dirtyFiles.length > 0) {
          ev.preventDefault();
          armNewSessionConfirm(src);
          return;
        }
      }
      resetNewSessionConfirm();
    } else if (src.dataset && src.dataset.confirmSwitch === "true") {
      if (state.busy) {
        ev.preventDefault();
        return;
      }
      if (!src.dataset.confirming && hasRunningWork()) {
        ev.preventDefault();
        armRunningWorkConfirm(src, "Park & switch");
        return;
      }
      resetNewSessionConfirmButton(src);
    } else if (src.dataset && src.dataset.confirmDelete === "true") {
      if (!src.dataset.confirming) {
        ev.preventDefault();
        armDeleteConfirm(src);
        return;
      }
      resetDeleteConfirm(src);
    }
  });
}
