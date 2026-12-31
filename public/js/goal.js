// Asynchronous goal mode: composer toggle, htmx banner refresh, and SSE hooks.

import { els, state } from "./context.js";
import { appendNotice, setTurnBusy } from "./timeline.js";
import { refreshBuffer } from "./buffer.js";
import { refreshHistory } from "./sessions.js";

export const GOAL_COMPOSER_HINT = "Goal mode — autonomous multi-step run · Esc to stop";
export const GOAL_MODE_ENABLED_TITLE = "Goal mode: autonomous multi-step run with live progress and goal ledger";
export const GOAL_MODE_MANUAL_TITLE = "Goal mode (staged only) — Auto-apply is Manual. buffer.model_can_apply is false: staged edits remain in the virtual buffer for operator review/apply (`!diff` / `!apply`); disk-dependent verification and commits will not see them";
export const GOAL_MODE_CONFIG_DISABLED_TITLE = "Goal mode (staged only) — buffer.model_can_apply is disabled by config. buffer.model_can_apply is false: staged edits remain in the virtual buffer for operator review/apply (`!diff` / `!apply`); disk-dependent verification and commits will not see them";
const DEFAULT_HINT = els.composerHint ? els.composerHint.textContent : "";

export function readGoalModeAvailability() {
  const select = document.getElementById("buffer-auto-apply");
  if (!select) return { modelCanApply: false, forbidden: false, reason: GOAL_MODE_MANUAL_TITLE };
  const forbidden = select.dataset.modelApplyForbidden === "true";
  const modelCanApply = select.dataset.modelCanApply === "true" && !forbidden;
  const serverTitle = (select.dataset.goalModeTitle || "").trim();
  const fallbackReason = modelCanApply
    ? GOAL_MODE_ENABLED_TITLE
    : forbidden
      ? GOAL_MODE_CONFIG_DISABLED_TITLE
      : GOAL_MODE_MANUAL_TITLE;
  return { modelCanApply, forbidden, reason: serverTitle || fallbackReason };
}

export function syncGoalModeAvailability() {
  const { modelCanApply, reason } = readGoalModeAvailability();
  if (els.btnGoalMode) {
    els.btnGoalMode.title = reason;
    els.btnGoalMode.dataset.goalStagedOnly = String(!modelCanApply);
    els.btnGoalMode.removeAttribute("aria-disabled");
  }
  return { modelCanApply, reason };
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

export function handleGoalStarted(_data) {
  state.goalActive = true;
  setTurnBusy(true);
  // #goal-banner renders the staged-only warning once via hx-trigger="goal_started".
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
  const notice = data.warning || (status === "completed"
    ? "Goal completed."
    : `Goal stopped: ${data.reason || "not marked complete"}`);
  const kind = data.warning || status !== "completed" ? "warning" : "success";
  appendNotice(notice, kind);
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
