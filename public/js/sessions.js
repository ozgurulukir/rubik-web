// Session lifecycle: hydrate, transcript preview, htmx-driven history & confirm guards.

import { els, state, getActiveSessionId } from "./context.js";
import { showToast } from "./toast.js";
import { setTurnBusy, showTranscriptLoading, hideTranscriptLoading, appendNotice } from "./timeline.js";
import { renderTranscriptMessages, restoreEmptyHeroIfTimelineEmpty } from "./transcript.js";
import { renderApprovalCard } from "./approvals.js";
import { closeMobileSidebar } from "./sidebar.js";

const CONFIRM_TIMEOUT_MS = 8000;
let confirmAnnounceTimer = null;

export async function hydrateActiveSession() {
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
    setViewingSessionId(targetSessionId);
    renderTranscriptMessages(Array.isArray(data.messages) ? data.messages : []);
    refreshHistory();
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
  const btn = document.getElementById("btn-new-session");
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

function armNewSessionConfirm(btn) {
  btn.dataset.confirming = "true";
  btn.classList.add("confirming");
  const label = btn.querySelector("span");
  if (label) label.textContent = "Discard changes & start new?";
  announceConfirmation("Unsaved changes will be discarded. Activate New conversation again to discard changes and start a new conversation.");
  if (btn._confirmTimer) clearTimeout(btn._confirmTimer);
  btn._confirmTimer = window.setTimeout(resetNewSessionConfirm, CONFIRM_TIMEOUT_MS);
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

export function bindSessions() {
  if (bindSessions._bound) return;
  bindSessions._bound = true;

  if (els.historyList) {
    els.historyList.addEventListener("click", (ev) => {
      const linkBtn = ev.target.closest(".history-link");
      if (!linkBtn || linkBtn.disabled) return;
      const targetId = linkBtn.dataset.sessionId;
      if (targetId) viewTranscript(targetId);
    });
  }

  document.addEventListener("htmx:before:request", (ev) => {
    const src = ev && ev.detail && ev.detail.ctx && ev.detail.ctx.sourceElement;
    if (!src) return;
    if (src.id === "btn-new-session") {
      if (state.busy) {
        ev.preventDefault();
        return;
      }
      if (state.dirtyFiles.length > 0 && !src.dataset.confirming) {
        ev.preventDefault();
        armNewSessionConfirm(src);
        return;
      }
      resetNewSessionConfirm();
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
