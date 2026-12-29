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
  refreshGoalStatus();
}

export function handleGoalProgress() {
  if (state.goalActive) refreshGoalStatus();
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
  refreshGoalStatus();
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
  refreshGoalStatus();
  appendNotice(data.reason || "Goal cancelled.", "warning");
  refreshBuffer();
}

export function handleGoalFailed(data) {
  state.goalActive = false;
  state.goalProgress = null;
  setTurnBusy(false);
  refreshGoalStatus();
  appendNotice(data.reason || "Goal failed.", "error");
}

export function handleGoalBusEvent(_data, eventName) {
  if (!state.goalActive) return;
  if (eventName === "goal_suspended" || eventName === "goal_finished") {
    refreshGoalStatus();
  }
}

export function bindGoalMode() {
  if (bindGoalMode._bound) return;
  bindGoalMode._bound = true;
  syncComposerMode();
  if (els.btnGoalMode) {
    els.btnGoalMode.addEventListener("click", () => setGoalMode(!state.goalMode));
  }
}
