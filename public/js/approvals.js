// Permission / ask-user approval cards backed by ERB partials and htmx 4.

import { els, state, getActiveSessionId } from "./context.js";
import { clearTimelineEmpty, scrollTimeline } from "./timeline.js";
import { isPaletteOpen } from "./palette.js";

function focusApprovalCard(card) {
  if (!card || isPaletteOpen()) return;
  const active = document.activeElement;
  if (active && active !== document.body && active !== els.promptInput) return;
  const focusTarget = card.querySelector(".approval-option-check input, .approval-input, .approval-actions .btn");
  if (focusTarget) focusTarget.focus();
}

export async function renderApprovalCard(data) {
  const id = data && data.id ? String(data.id) : "";
  if (!id || state.approvalCards.has(id) || document.querySelector(`[data-approval-id="${CSS.escape(id)}"]`)) return;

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
  if (!card || typeof card.querySelectorAll !== "function") return;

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
}
