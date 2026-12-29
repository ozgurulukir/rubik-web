// Asynchronous goal mode: composer toggle, live progress banner, and cancel.

import { els, state, getActiveSessionId } from "./context.js";
import { apiPost } from "./api.js";
import { showToast } from "./toast.js";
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

export function showGoalBanner(goal, maxSteps) {
  state.goalActive = true;
  if (!els.goalBanner) return;
  els.goalBanner.classList.remove("hidden");
  if (els.goalBannerTitle) els.goalBannerTitle.textContent = "Goal in progress";
  if (els.goalBannerDetail) {
    els.goalBannerDetail.textContent = goal ? String(goal).slice(0, 180) : "Autonomous goal run";
  }
  if (els.goalBannerProgress) {
    els.goalBannerProgress.textContent = maxSteps ? `0 / ${maxSteps} steps` : "";
  }
  if (els.btnGoalCancel) els.btnGoalCancel.disabled = false;
}

export function updateGoalProgress(data) {
  state.goalProgress = data;
  if (!els.goalBanner || !state.goalActive) return;
  if (els.goalBannerProgress && typeof data.max_steps === "number") {
    els.goalBannerProgress.textContent = `${data.steps || 0} / ${data.max_steps} steps`;
  }
  if (els.goalBannerTitle && data.status) {
    els.goalBannerTitle.textContent = data.status === "suspended" ? "Goal suspended" : "Goal in progress";
  }
}

export function updateGoalLedger(data) {
  if (!els.goalBannerDetail || !state.goalActive) return;
  if (typeof data.rev === "number") {
    els.goalBannerDetail.textContent = `Goal ledger updated (rev ${data.rev})`;
  }
}

export function hideGoalBanner() {
  state.goalActive = false;
  state.goalProgress = null;
  if (!els.goalBanner) return;
  els.goalBanner.classList.add("hidden");
  if (els.btnGoalCancel) els.btnGoalCancel.disabled = false;
}

export function handleGoalStarted(data) {
  setTurnBusy(true);
  showGoalBanner(data.goal, data.max_steps);
}

export function handleGoalProgress(data) {
  updateGoalProgress(data);
}

export function handleGoalLedgerUpdated(data) {
  updateGoalLedger(data);
}

export function handleGoalCompleted(data) {
  hideGoalBanner();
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
  hideGoalBanner();
  setTurnBusy(false);
  appendNotice(data.reason || "Goal cancelled.", "warning");
  refreshBuffer();
}

export function handleGoalFailed(data) {
  hideGoalBanner();
  setTurnBusy(false);
  appendNotice(data.reason || "Goal failed.", "error");
}

export function handleGoalBusEvent(data, eventName) {
  if (!state.goalActive) return;
  if (eventName === "goal_suspended") {
    if (els.goalBannerTitle) els.goalBannerTitle.textContent = "Goal suspended";
    if (els.goalBannerDetail && data.last_error) els.goalBannerDetail.textContent = String(data.last_error).slice(0, 180);
  } else if (eventName === "goal_finished" && data.status === "suspended") {
    if (els.goalBannerTitle) els.goalBannerTitle.textContent = "Goal suspended";
  }
}

export async function refreshGoalStatus() {
  if (state.viewingSessionId) return;
  try {
    const res = await fetch(`/sessions/${encodeURIComponent(getActiveSessionId())}/goals`);
    if (!res.ok) return;
    const data = await res.json();
    if (data.active && data.goal_state) {
      showGoalBanner(data.goal_state.goal, data.goal_state.max_steps);
      updateGoalProgress({
        status: data.goal_state.status,
        steps: data.goal_state.steps,
        max_steps: data.goal_state.max_steps
      });
    } else if (!data.active) {
      hideGoalBanner();
    }
  } catch (_err) {
    // Ignore transient network errors; SSE remains the live source of truth.
  }
}

export async function cancelGoalRun() {
  if (els.btnGoalCancel) els.btnGoalCancel.disabled = true;
  const res = await apiPost(`/sessions/${encodeURIComponent(getActiveSessionId())}/goals/cancel`, {});
  if (!res.ok) {
    if (els.btnGoalCancel) els.btnGoalCancel.disabled = false;
    showToast(res.data.error || `Cancel failed (${res.status})`, "error");
  }
}

export function bindGoalMode() {
  if (bindGoalMode._bound) return;
  bindGoalMode._bound = true;
  syncComposerMode();
  if (els.btnGoalMode) {
    els.btnGoalMode.addEventListener("click", () => setGoalMode(!state.goalMode));
  }
  if (els.btnGoalCancel) {
    els.btnGoalCancel.addEventListener("click", cancelGoalRun);
  }
}
