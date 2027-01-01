// Permission / ask-user approval cards backed by ERB partials and htmx 4.

import { els, state, getActiveSessionId } from "./context.js";
import { clearTimelineEmpty, scrollTimeline } from "./timeline.js";
import { isPaletteOpen } from "./palette.js";
import { announceConfirmation } from "./toast.js";

const MAX_RESOLVED_TOMBSTONES = 200;

// Pending approval ids are tracked per session, independent of which transcript
// is on screen: viewing another conversation must never clear the active
// session's parked approval count.
export function setPendingApprovals(sessionId, approvals) {
  const key = String(sessionId || "");
  if (!key) return;
  const ids = new Set();
  (Array.isArray(approvals) ? approvals : []).forEach((item) => {
    if (item && item.id) ids.add(String(item.id));
  });
  state.pendingApprovals.set(key, ids);
}

export function trackApprovalEvent(eventName, data) {
  const eventSessionId = data && data.session_id ? String(data.session_id) : getActiveSessionId();
  const id = data && data.id ? String(data.id) : "";
  if (!eventSessionId || !id) return;
  const ids = state.pendingApprovals.get(eventSessionId) || new Set();
  if (eventName === "approval_requested") {
    ids.add(id);
  } else if (eventName === "approval_resolved") {
    ids.delete(id);
  } else {
    return;
  }
  state.pendingApprovals.set(eventSessionId, ids);
}

function focusApprovalCard(card) {
  if (!card || isPaletteOpen()) return;
  const active = document.activeElement;
  if (active && active !== document.body && active !== els.promptInput) return;
  const focusTarget = card.querySelector(".approval-option-check input, .approval-input, .approval-actions .btn");
  if (focusTarget) focusTarget.focus();
}

function markResolvedApproval(id) {
  const tombstones = state.resolvedApprovalCards;
  tombstones.delete(id);
  tombstones.add(id);
  while (tombstones.size > MAX_RESOLVED_TOMBSTONES) {
    tombstones.delete(tombstones.values().next().value);
  }
}

function focusResolvedApproval(card) {
  if (!card || isPaletteOpen()) return;
  const active = document.activeElement;
  if (active && active !== document.body && !card.contains(active)) return;
  const statusBadge = card.querySelector(".approval-status");
  if (statusBadge) {
    if (!statusBadge.hasAttribute("tabindex")) statusBadge.setAttribute("tabindex", "-1");
    statusBadge.focus({ preventScroll: true });
    return;
  }
  const nextSibling = card.nextElementSibling;
  const nextCard = nextSibling ? nextSibling.closest(".approval-card:not(.approval-resolved)") : null;
  const focusTarget = nextCard && nextCard.querySelector(".approval-option-check input, .approval-input, .approval-actions .btn");
  if (focusTarget) {
    focusTarget.focus({ preventScroll: true });
    return;
  }
  if (!card.hasAttribute("tabindex")) card.setAttribute("tabindex", "-1");
  card.focus({ preventScroll: true });
}

function announceApprovalResolution(label) {
  announceConfirmation(label ? `Approval resolved: ${label}` : "Approval resolved");
}

export async function renderApprovalCard(data) {
  const id = data && data.id ? String(data.id) : "";
  if (!id || state.resolvedApprovalCards.has(id) || state.approvalCards.has(id) ||
      document.querySelector(`[data-approval-id="${CSS.escape(id)}"]`)) return;

  // Reserve slot before fetch so concurrent hydrate + SSE cannot double-render.
  state.approvalCards.set(id, true);
  clearTimelineEmpty();
  try {
    const res = await fetch(`/sessions/${encodeURIComponent(getActiveSessionId())}/partials/approvals/${encodeURIComponent(id)}`);
    if (!res.ok) {
      state.approvalCards.delete(id);
      return;
    }
    const html = await res.text();
    // approval_resolved may have arrived while the partial fetch was in flight:
    // never append pre-resolution HTML with live controls for a resolved id.
    if (state.resolvedApprovalCards.has(id)) {
      state.approvalCards.delete(id);
      return;
    }
    if (document.querySelector(`[data-approval-id="${CSS.escape(id)}"]`)) return;

    const template = document.createElement("template");
    template.innerHTML = html.trim();
    const card = template.content.firstElementChild;
    if (!card) {
      state.approvalCards.delete(id);
      return;
    }
    els.timeline.appendChild(card);
    if (window.htmx && typeof window.htmx.process === "function") {
      window.htmx.process(card);
    }
    state.approvalCards.set(id, card);
    scrollTimeline(true);
    focusApprovalCard(card);
  } catch (_err) {
    state.approvalCards.delete(id);
  }
}

export function resolveApprovalCard(data) {
  const id = data && data.id ? String(data.id) : "";
  const card = (id && document.querySelector(`[data-approval-id="${CSS.escape(id)}"]`)) || state.approvalCards.get(id);
  // Drop the reservation/entry on resolve so resolved cards cannot leak or
  // block a future render with the same id (also covers the placeholder
  // `true` reserved while the partial fetch is still in flight).
  if (id) state.approvalCards.delete(id);
  const firstResolve = Boolean(id && !state.resolvedApprovalCards.has(id));
  if (id) markResolvedApproval(id);
  if (!card || typeof card.querySelectorAll !== "function") {
    // The partial fetch is still in flight (placeholder `true`), so there is
    // nothing in the DOM to focus or update — announce the decision once here.
    if (firstResolve) announceApprovalResolution(data.decision || "resolved");
    return;
  }

  card.classList.add("approval-resolved");
  card.querySelectorAll("button, input").forEach((el) => { el.disabled = true; });

  const statusBadge = card.querySelector(".approval-status");
  if (!statusBadge) return;
  const decision = data.decision || "resolved";
  let answerLabel = data.answer;
  if (typeof answerLabel === "string" && answerLabel.startsWith("[")) {
    try {
      const parsed = JSON.parse(answerLabel);
      if (Array.isArray(parsed)) answerLabel = parsed.join(", ");
    } catch (_err) {
      // Keep raw answer text when it is not a JSON array.
    }
  }
  statusBadge.textContent = answerLabel ? `${decision}: ${answerLabel}` : decision;
  const isPositive = decision === "approve" || decision === "answer";
  statusBadge.className = `badge ${isPositive ? "badge-success" : "badge-error"} approval-status`;
  if (firstResolve) {
    focusResolvedApproval(card);
    announceApprovalResolution(statusBadge.textContent);
  }
}

// htmx outerHTML swaps detach the triggered control, dropping focus to <body>.
// Restore focus to the resolved status badge and announce the decision once
// (the SSE resolution may already have done so for the same approval).
export function bindApprovals() {
  if (bindApprovals._bound) return;
  bindApprovals._bound = true;
  document.addEventListener("htmx:after:swap", (ev) => {
    const ctx = ev && ev.detail && ev.detail.ctx;
    const oldTarget = ctx && ctx.target;
    const id = oldTarget && oldTarget.dataset ? oldTarget.dataset.approvalId : "";
    if (!id) return;
    const card = document.querySelector(`[data-approval-id="${CSS.escape(id)}"]`);
    if (!card || !card.classList.contains("approval-resolved")) return;
    const firstResolve = !state.resolvedApprovalCards.has(id);
    markResolvedApproval(id);
    state.approvalCards.delete(id);
    if (!firstResolve) return;
    const statusBadge = card.querySelector(".approval-status");
    focusResolvedApproval(card);
    announceApprovalResolution(statusBadge ? statusBadge.textContent : "");
  });
}
