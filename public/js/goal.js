// Asynchronous goal mode: composer toggle, htmx banner refresh, and SSE hooks.

import { els, state } from "./context.js";
import { appendNotice, setTurnBusy } from "./timeline.js";
import { refreshBuffer } from "./buffer.js";
import { refreshHistory } from "./sessions.js";

export const GOAL_COMPOSER_HINT = "Goal mode — autonomous multi-step run · Esc to stop";
const DEFAULT_HINT = els.composerHint ? els.composerHint.textContent : "";

export function syncComposerMode() {
  if (els.btnGoalMode) els.btnGoalMode.setAttribute("aria-pressed", String(state.goalMode));
  if (els.btnPlanMode) els.btnPlanMode.setAttribute("aria-pressed", String(state.planOnly));
  if (els.composerPlanOnly) els.composerPlanOnly.value = String(Boolean(state.planOnly));
  if (els.composerGoalMode) els.composerGoalMode.value = String(Boolean(state.goalMode));
  if (els.composerHint) {
    els.composerHint.textContent = state.goalMode
      ? GOAL_COMPOSER_HINT
      : state.planOnly
        ? "Plan only — Rubik will read and propose, no files changed"
        : DEFAULT_HINT;
  }
}

export function setGoalMode(enabled) {
  state.goalMode = enabled === true;
  if (state.goalMode) state.planOnly = false;
  syncComposerMode();
}

export function refreshGoalStatus() {
  if (state.viewingSessionId) return;
  document.dispatchEvent(new CustomEvent("rubik:refresh-goal"));
}

export function cancelGoalRun() {
  const btn = document.getElementById("btn-goal-cancel");
  if (btn) btn.click();
}

export function handleGoalStarted() {
  state.goalActive = true;
  setTurnBusy(true);
}

export function handleGoalProgress() {
  // #goal-banner refreshes declaratively via hx-trigger="goal_progress from:document".
}

export function handleGoalLedgerUpdated(data) {
  const detailEl = document.getElementById("goal-banner-detail");
  if (detailEl && state.goalActive && typeof data.rev === "number") {
    detailEl.textContent = `Goal ledger updated (rev ${data.rev})`;
  }
}

export function handleGoalCompleted(data) {
  state.goalActive = false;
  state.goalProgress = null;
  setTurnBusy(false);
  const status = data.status || "completed";
  const notice = status === "completed"
    ? "Goal completed."
    : `Goal stopped: ${data.reason || "not marked complete"}`;
  appendNotice(notice, status === "completed" ? "success" : "warning");
  refreshBuffer();
  refreshHistory();
}

export function handleGoalCancelled(data) {
  state.goalActive = false;
  state.goalProgress = null;
  setTurnBusy(false);
  appendNotice(data.reason || "Goal cancelled.", "warning");
  refreshBuffer();
}

export function handleGoalFailed(data) {
  state.goalActive = false;
  state.goalProgress = null;
  setTurnBusy(false);
  appendNotice(data.reason || "Goal failed.", "error");
}

export function handleGoalBusEvent(_data, _eventName) {
  // #goal-banner refreshes declaratively via hx-trigger for goal_suspended / goal_finished.
}

export function bindGoalMode() {
  syncComposerMode();
  if (els.btnGoalMode && els.btnGoalMode.dataset.rubikBound !== "true") {
    els.btnGoalMode.dataset.rubikBound = "true";
    els.btnGoalMode.addEventListener("click", () => setGoalMode(!state.goalMode));
  }
}
