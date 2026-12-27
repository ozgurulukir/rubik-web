// Composer: submit, plan mode, model picker, stop, auto-grow.

import { els, state, sessionId, DEFAULT_COMPOSER_HINT } from "./context.js";
import { apiPost } from "./api.js";
import { showToast } from "./toast.js";
import { appendUserMessage, setTurnBusy, showThinking, appendNotice, updateSendState } from "./timeline.js";
import { renderHistoryList } from "./sessions.js";

export async function refreshModels() {
  if (!els.modelSelect) return;
  try {
    const res = await fetch(`/sessions/${encodeURIComponent(sessionId)}/models`);
    if (!res.ok) return;
    const data = await res.json();
    const models = Array.isArray(data.models) ? data.models : [];

    els.modelSelect.innerHTML = "";
    models.forEach((entry) => {
      const opt = document.createElement("option");
      opt.value = JSON.stringify({ role: entry.role, model: entry.name });
      opt.textContent = `${entry.name} (${entry.role})`;
      if (entry.role === data.active_role && entry.name === data.active_model) {
        opt.selected = true;
      }
      els.modelSelect.appendChild(opt);
    });

    if (els.activeModel && data.active_model) {
      els.activeModel.textContent = data.active_model;
    }
    if (els.streamSubtitleModel && data.active_model) {
      els.streamSubtitleModel.textContent = data.active_model;
    }
  } catch (_err) {
    // Ignore transient network errors.
  }
}

export function bindComposer() {
  if (els.btnPlanMode) {
    els.btnPlanMode.addEventListener("click", () => {
      state.planOnly = !state.planOnly;
      els.btnPlanMode.setAttribute("aria-pressed", String(state.planOnly));
      if (els.composerHint) {
        els.composerHint.textContent = state.planOnly
          ? "Plan only — Rubik will read and propose, no files changed"
          : DEFAULT_COMPOSER_HINT;
      }
      showToast(state.planOnly ? "Plan mode enabled (read-only)" : "Agent mode enabled", "info");
    });
  }

  els.composerForm.addEventListener("submit", async (ev) => {
    ev.preventDefault();
    if (state.busy) return;
    const prompt = els.promptInput.value.trim();
    if (!prompt) return;

    state.viewingSessionId = null;
    renderHistoryList();
    const hadCustomTitle = state.hasCustomTitle;
    const previousTitle = els.conversationTitle ? els.conversationTitle.textContent : "";
    const userCard = appendUserMessage(prompt, true);
    els.promptInput.value = "";
    els.promptInput.style.height = "auto";
    setTurnBusy(true);
    showThinking(state.planOnly ? "Planning your request" : "Rubik is thinking");

    const res = await apiPost(`/sessions/${encodeURIComponent(sessionId)}/turns`, {
      prompt,
      plan_only: state.planOnly
    });
    if (!res.ok) {
      userCard.remove();
      if (!hadCustomTitle) {
        state.hasCustomTitle = false;
        if (els.conversationTitle) els.conversationTitle.textContent = previousTitle;
      }
      els.promptInput.value = prompt;
      setTurnBusy(false);
      els.promptInput.dispatchEvent(new Event("input"));
      appendNotice(res.data.error || `Request failed (${res.status})`, "error");
    }
  });

  els.promptInput.addEventListener("keydown", (ev) => {
    if (ev.isComposing || ev.keyCode === 229) return;
    if (ev.key === "Enter" && !ev.shiftKey) {
      ev.preventDefault();
      els.composerForm.requestSubmit();
    }
  });

  if (els.btnStop) {
    els.btnStop.addEventListener("click", async () => {
      els.btnStop.disabled = true;
      const res = await apiPost(`/sessions/${encodeURIComponent(sessionId)}/cancel`, {});
      if (!res.ok) {
        els.btnStop.disabled = false;
        showToast(res.data.error || `Cancel failed (${res.status})`, "error");
      }
    });
  }

  if (els.modelSelect) {
    els.modelSelect.addEventListener("change", async () => {
      let payload = {};
      try {
        payload = JSON.parse(els.modelSelect.value);
      } catch (_err) {
        payload = { model: els.modelSelect.value };
      }
      const res = await apiPost(`/sessions/${encodeURIComponent(sessionId)}/model`, payload);
      if (!res.ok) {
        showToast(res.data.error || "Failed to switch model", "error");
        return;
      }
      if (els.activeModel && res.data.active_model) {
        els.activeModel.textContent = res.data.active_model;
      }
      if (els.streamSubtitleModel && res.data.active_model) {
        els.streamSubtitleModel.textContent = res.data.active_model;
      }
      showToast(`Model switched to ${res.data.active_model || payload.model}`, "info");
    });
  }

  if (els.promptInput) {
    const autoGrow = () => {
      els.promptInput.style.height = "auto";
      els.promptInput.style.height = `${Math.min(els.promptInput.scrollHeight, 200)}px`;
    };
    els.promptInput.addEventListener("input", () => {
      autoGrow();
      updateSendState();
    });
  }
}
