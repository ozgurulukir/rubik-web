// Asynchronous goal mode: composer toggle, htmx banner refresh, and SSE hooks.

import { els, state } from "./context.js";
import { appendNotice, setTurnBusy } from "./timeline.js";
import { refreshBuffer } from "./buffer.js";
import { refreshHistory } from "./sessions.js";
import { showToast } from "./toast.js";

export const GOAL_COMPOSER_HINT = "Goal mode — autonomous multi-step run · Esc to stop";
export const GOAL_MODE_ENABLED_TITLE = "Goal mode: autonomous multi-step run with live progress and goal ledger";
export const GOAL_MODE_MANUAL_TITLE = "Goal mode requires Auto-apply (on_test, on_finish, or always) because buffer.model_can_apply is disabled in manual mode";
export const GOAL_MODE_CONFIG_DISABLED_TITLE = "Goal mode unavailable: buffer.model_can_apply is disabled by config";
const DEFAULT_HINT = els.composerHint ? els.composerHint.textContent : "";

export function readGoalModeAvailability() {
  const select = document.getElementById("buffer-auto-apply");
  if (!select) return { available: false, forbidden: false, reason: GOAL_MODE_MANUAL_TITLE };
  const forbidden = select.dataset.modelApplyForbidden === "true";
  const available = select.dataset.modelCanApply === "true" && !forbidden;
  const serverTitle = (select.dataset.goalModeTitle || "").trim();
  const fallbackReason = available
    ? GOAL_MODE_ENABLED_TITLE
    : forbidden
      ? GOAL_MODE_CONFIG_DISABLED_TITLE
      : GOAL_MODE_MANUAL_TITLE;
  return { available, forbidden, reason: serverTitle || fallbackReason };
}

export function syncGoalModeAvailability() {
  const { available, reason } = readGoalModeAvailability();
  if (els.btnGoalMode) {
    els.btnGoalMode.title = reason;
    if (available) els.btnGoalMode.removeAttribute("aria-disabled");
    else els.btnGoalMode.setAttribute("aria-disabled", "true");
  }
  if (!available && state.goalMode) {
    state.goalMode = false;
    syncComposerMode();
    showToast(reason, "warning");
  }
  return available;
}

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
  if (enabled === true) {
    const { available, reason } = readGoalModeAvailability();
    if (!available) {
      state.goalMode = false;
      syncComposerMode();
      showToast(reason, "warning");
      return false;
    }
  }
  state.goalMode = enabled === true;
  if (state.goalMode) state.planOnly = false;
  syncComposerMode();
  return true;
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
  syncGoalModeAvailability();
  syncComposerMode();
  if (els.btnGoalMode && els.btnGoalMode.dataset.rubikBound !== "true") {
    els.btnGoalMode.dataset.rubikBound = "true";
    els.btnGoalMode.addEventListener("click", () => setGoalMode(!state.goalMode));
  }
}
