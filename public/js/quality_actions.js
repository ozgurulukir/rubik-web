// Quality actions (test / lint / format): htmx POST triggers + SSE output bridge.

import { state } from "./context.js";
import { refreshBuffer } from "./buffer.js";

const MAX_OUTPUT_CHARS = 16000;
const ACTION_LABELS = { test: "Tests", lint: "Lint", format: "Format" };

function qualityButtons() {
  return [
    document.getElementById("btn-quality-test"),
    document.getElementById("btn-quality-lint"),
    document.getElementById("btn-quality-format")
  ].filter(Boolean);
}

function setButtonsDisabled(disabled) {
  qualityButtons().forEach((btn) => { btn.disabled = disabled; });
}

function renderOutput() {
  const outputEl = document.getElementById("quality-output");
  if (!outputEl) return;
  outputEl.textContent = state.qualityOutput;
  outputEl.classList.toggle("hidden", !state.qualityOutput);
  outputEl.scrollTop = outputEl.scrollHeight;
}

export function appendQualityOutput(text) {
  if (!text) return;
  state.qualityOutput = (state.qualityOutput + text).slice(-MAX_OUTPUT_CHARS);
  renderOutput();
}

export function handleQualityCompleted(data) {
  state.qualityRunning = false;
  setButtonsDisabled(false);
  const statusEl = document.getElementById("quality-status");
  if (statusEl && data && data.action) {
    const label = ACTION_LABELS[data.action] || data.action || "Quality action";
    statusEl.textContent = data.ok ? `${label} passed` : `${label} failed (exit ${data.exit_code})`;
  }
  refreshBuffer();
  document.dispatchEvent(new CustomEvent("rubik:refresh-buffer-recovery"));
  document.dispatchEvent(new CustomEvent("rubik:refresh-buffer-panel"));
}

export function runQualityAction(action) {
  const idMap = { test: "btn-quality-test", lint: "btn-quality-lint", format: "btn-quality-format" };
  const btn = document.getElementById(idMap[action]);
  if (btn && !state.qualityRunning) btn.click();
}

export function bindQualityActions() {
  if (bindQualityActions._bound) return;
  bindQualityActions._bound = true;

  document.addEventListener("htmx:before:request", (ev) => {
    const src = ev && ev.detail && ev.detail.ctx && ev.detail.ctx.sourceElement;
    if (!src || !["btn-quality-test", "btn-quality-lint", "btn-quality-format"].includes(src.id)) return;
    if (state.qualityRunning) {
      ev.preventDefault();
      return;
    }
    const action = src.id.replace("btn-quality-", "");
    state.qualityRunning = true;
    state.qualityOutput = "";
    setButtonsDisabled(true);
    renderOutput();
    const statusEl = document.getElementById("quality-status");
    if (statusEl) statusEl.textContent = `Running ${ACTION_LABELS[action] || action}…`;
  });

  document.addEventListener("rubik:quality-completed", () => {
    state.qualityRunning = false;
    setButtonsDisabled(false);
    const outputEl = document.getElementById("quality-output");
    if (outputEl) state.qualityOutput = outputEl.textContent || "";
  });
}
