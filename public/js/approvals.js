// Permission / ask-user approval cards.

import { els, state, getActiveSessionId } from "./context.js";
import { formatJson } from "./util.js";
import { apiPost } from "./api.js";
import { appendNotice, clearTimelineEmpty, scrollTimeline } from "./timeline.js";
import { isPaletteOpen } from "./palette.js";

export function renderApprovalCard(data) {
  const id = data.id;
  // De-dupe across hydrate + SSE: a card already in the DOM (or already
  // queued in the map) must not render twice.
  if (!id || state.approvalCards.has(id) || document.querySelector(`[data-approval-id="${CSS.escape(String(id))}"]`)) return;
  clearTimelineEmpty();

  const kind = data.kind || "approval";
  const isAskUser = kind === "ask_user";
  const isMulti = isAskUser && !!(data.details && data.details.multi_select === true);
  const options = Array.isArray(data.options) ? data.options : [];
  const details = data.details && Object.keys(data.details).length > 0 ? formatJson(data.details) : "";

  const card = document.createElement("article");
  card.className = "approval-card";
  card.dataset.approvalId = id;
  card.innerHTML = `
    <div class="approval-header">
      <span class="badge badge-accent approval-kind"></span>
      <span class="badge badge-muted approval-status">pending</span>
    </div>
    <div class="approval-title"></div>
    <details class="approval-details-wrap hidden">
      <summary>Details</summary>
      <pre class="tool-pre approval-details"></pre>
    </details>
    <div class="approval-options hidden"></div>
    <div class="approval-answer-row hidden">
      <input type="text" class="approval-input" placeholder="Type your answer…" aria-label="Type your answer" autocomplete="off" />
      <button type="button" class="btn btn-primary btn-sm approval-submit">Submit</button>
    </div>
    <div class="approval-actions"></div>
  `;

  card.querySelector(".approval-kind").textContent = isAskUser ? "Question" : (kind === "approval" ? "Permission" : kind);
  card.querySelector(".approval-title").textContent = data.title || (isAskUser ? "Rubik has a question for you" : "Rubik needs your permission");

  if (details) {
    const detailsEl = card.querySelector(".approval-details");
    detailsEl.textContent = details;
    card.querySelector(".approval-details-wrap").classList.remove("hidden");
  }

  const submitDecision = async (decision, answer) => {
    card.querySelectorAll("button, input").forEach((el) => { el.disabled = true; });
    const payload = answer !== undefined ? { decision, answer } : { decision };
    const res = await apiPost(
      `/sessions/${encodeURIComponent(getActiveSessionId())}/approvals/${encodeURIComponent(id)}`,
      payload
    );
    if (!res.ok) {
      appendNotice(res.data.error || `Approval failed (${res.status})`, "error");
      if (res.status !== 409) {
        card.querySelectorAll("button, input").forEach((el) => { el.disabled = false; });
      }
    }
  };

  if (options.length > 0) {
    const optionsEl = card.querySelector(".approval-options");
    optionsEl.classList.remove("hidden");
    if (isMulti) {
      options.forEach((opt) => {
        const label = document.createElement("label");
        label.className = "approval-option-check";
        const box = document.createElement("input");
        box.type = "checkbox";
        box.value = opt;
        label.append(box, document.createTextNode(opt));
        optionsEl.appendChild(label);
      });
    } else {
      options.forEach((opt) => {
        const btn = document.createElement("button");
        btn.type = "button";
        btn.className = "btn btn-sm";
        btn.textContent = opt;
        btn.addEventListener("click", () => submitDecision("answer", opt));
        optionsEl.appendChild(btn);
      });
    }
  }

  const actionsEl = card.querySelector(".approval-actions");
  if (isAskUser) {
    const answerRow = card.querySelector(".approval-answer-row");
    answerRow.classList.remove("hidden");
    const inputEl = card.querySelector(".approval-input");
    const submitBtn = card.querySelector(".approval-submit");
    if (isMulti) {
      inputEl.classList.add("hidden");
      submitBtn.addEventListener("click", () => {
        const selected = [...card.querySelectorAll(".approval-option-check input:checked")].map((el) => el.value);
        if (selected.length === 0) {
          appendNotice("Select at least one option", "error");
          return;
        }
        submitDecision("answer", JSON.stringify(selected));
      });
    } else {
      submitBtn.addEventListener("click", () => submitDecision("answer", inputEl.value));
    }
    inputEl.addEventListener("keydown", (ev) => {
      if (ev.key === "Enter") {
        ev.preventDefault();
        submitDecision("answer", inputEl.value);
      }
    });

    const denyBtn = document.createElement("button");
    denyBtn.type = "button";
    denyBtn.className = "btn btn-danger btn-sm";
    denyBtn.textContent = "Cancel";
    denyBtn.addEventListener("click", () => submitDecision("deny"));
    actionsEl.appendChild(denyBtn);
  } else {
    const approveBtn = document.createElement("button");
    approveBtn.type = "button";
    approveBtn.className = "btn btn-success btn-sm";
    approveBtn.textContent = "Approve";
    approveBtn.addEventListener("click", () => submitDecision("approve"));

    const denyBtn = document.createElement("button");
    denyBtn.type = "button";
    denyBtn.className = "btn btn-danger btn-sm";
    denyBtn.textContent = "Deny";
    denyBtn.addEventListener("click", () => submitDecision("deny"));

    actionsEl.appendChild(approveBtn);
    actionsEl.appendChild(denyBtn);
  }

  els.timeline.appendChild(card);
  state.approvalCards.set(id, card);
  scrollTimeline(true);

  if (!isPaletteOpen()) {
    const active = document.activeElement;
    if (!active || active === document.body || active === els.promptInput) {
      const focusTarget = isMulti
        ? card.querySelector(".approval-option-check input")
        : isAskUser
          ? card.querySelector(".approval-input")
          : card.querySelector(".approval-actions .btn");
      if (focusTarget) focusTarget.focus();
    }
  }
}

export function resolveApprovalCard(data) {
  const card = state.approvalCards.get(data.id);
  if (!card) return;

  card.classList.add("approval-resolved");
  card.querySelectorAll("button, input").forEach((el) => { el.disabled = true; });

  const statusBadge = card.querySelector(".approval-status");
  const decision = data.decision || "resolved";
  let answerLabel = data.answer;
  if (typeof answerLabel === "string" && answerLabel.startsWith("[")) {
    try {
      const parsed = JSON.parse(answerLabel);
      if (Array.isArray(parsed)) answerLabel = parsed.join(", ");
    } catch {
      // Keep the raw answer text when it is not a JSON array.
    }
  }
  const label = answerLabel ? `${decision}: ${answerLabel}` : decision;
  statusBadge.textContent = label;
  const isPositive = decision === "approve" || decision === "answer";
  statusBadge.className = `badge ${isPositive ? "badge-success" : "badge-error"} approval-status`;
}
