// Fixed allowlisted quality actions (test / lint / format) with SSE output.

import { els, state, getActiveSessionId } from "./context.js";
import { apiPost } from "./api.js";
import { showToast } from "./toast.js";
import { refreshBuffer } from "./buffer.js";
import { refreshSnapshots } from "./buffer_recovery.js";

const MAX_OUTPUT_CHARS = 16000;
const ACTION_LABELS = { test: "Tests", lint: "Lint", format: "Format" };

function setButtonsDisabled(disabled) {
  [els.btnQualityTest, els.btnQualityLint, els.btnQualityFormat].forEach((btn) => {
    if (btn) btn.disabled = disabled;
  });
}

function renderOutput() {
  if (!els.qualityOutput) return;
  els.qualityOutput.textContent = state.qualityOutput;
  els.qualityOutput.classList.toggle("hidden", !state.qualityOutput);
  els.qualityOutput.scrollTop = els.qualityOutput.scrollHeight;
}

export function appendQualityOutput(text) {
  if (!text) return;
  state.qualityOutput = (state.qualityOutput + text).slice(-MAX_OUTPUT_CHARS);
  renderOutput();
}

export function handleQualityCompleted(data) {
  if (!state.qualityRunning) return;
  state.qualityRunning = false;
  setButtonsDisabled(false);
  const label = ACTION_LABELS[data.action] || data.action || "Quality action";
  if (els.qualityStatus) {
    els.qualityStatus.textContent = data.ok ? `${label} passed` : `${label} failed (exit ${data.exit_code})`;
  }
  if (!data.ok) showToast(`${label} failed (exit ${data.exit_code})`, "error");
  refreshBuffer();
  refreshSnapshots();
}

export async function runQualityAction(action) {
  if (state.qualityRunning) return;
  state.qualityRunning = true;
  state.qualityOutput = "";
  setButtonsDisabled(true);
  renderOutput();
  if (els.qualityStatus) els.qualityStatus.textContent = `Running ${ACTION_LABELS[action] || action}…`;

  const res = await apiPost(`/sessions/${encodeURIComponent(getActiveSessionId())}/quality_actions`, { action });
  if (!res.ok) {
    state.qualityRunning = false;
    setButtonsDisabled(false);
    if (els.qualityStatus) els.qualityStatus.textContent = "";
    showToast(res.data.error || `Failed to run ${action}`, "error");
    return;
  }
  // SSE already streamed the output; the HTTP response carries the final status.
  if (typeof res.data.output === "string" && !state.qualityOutput) appendQualityOutput(res.data.output);
  handleQualityCompleted(res.data);
}

export function bindQualityActions() {
  if (bindQualityActions._bound) return;
  bindQualityActions._bound = true;
  if (els.btnQualityTest) els.btnQualityTest.addEventListener("click", () => runQualityAction("test"));
  if (els.btnQualityLint) els.btnQualityLint.addEventListener("click", () => runQualityAction("lint"));
  if (els.btnQualityFormat) els.btnQualityFormat.addEventListener("click", () => runQualityAction("format"));
}
