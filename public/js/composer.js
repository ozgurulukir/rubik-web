// Composer: submit, plan mode, model picker, stop, auto-grow.

import { els, state, getActiveSessionId } from "./context.js";
import { apiPost } from "./api.js";
import { showToast } from "./toast.js";
import { appendUserMessage, setTurnBusy, showThinking, appendNotice, updateSendState } from "./timeline.js";
import { refreshHistory, setViewingSessionId } from "./sessions.js";
import { syncComposerMode } from "./goal.js";

let modelEntries = [];
let activeModelIndex = 0;
let activeDescendantIndex = -1;

function closeModelMenu(restoreFocus = false) {
  if (!els.modelMenu || !els.modelSelect) return;
  if (els.modelMenu.classList.contains("hidden")) return;
  els.modelMenu.classList.add("hidden");
  els.modelSelect.setAttribute("aria-expanded", "false");
  els.modelSelect.removeAttribute("aria-activedescendant");
  activeDescendantIndex = -1;
  if (restoreFocus) els.modelSelect.focus();
}

function setActiveDescendant(idx) {
  if (!els.modelMenu || !els.modelSelect) return;
  const items = els.modelMenu.querySelectorAll(".composer-select-option");
  if (items.length === 0) return;
  activeDescendantIndex = ((idx % items.length) + items.length) % items.length;
  items.forEach((btn, i) => {
    btn.classList.toggle("is-active", i === activeDescendantIndex);
    btn.setAttribute("aria-selected", String(i === activeModelIndex));
  });
  const activeEl = items[activeDescendantIndex];
  if (activeEl.id) els.modelSelect.setAttribute("aria-activedescendant", activeEl.id);
  activeEl.scrollIntoView({ block: "nearest" });
}

function openModelMenu() {
  if (!els.modelMenu || !els.modelSelect || modelEntries.length === 0) return;
  els.modelMenu.classList.remove("hidden");
  els.modelSelect.setAttribute("aria-expanded", "true");
  setActiveDescendant(activeModelIndex >= 0 ? activeModelIndex : 0);
}

async function selectModelEntry(index) {
  const entry = modelEntries[index];
  if (!entry) return;
  closeModelMenu(true);
  const payload = { role: entry.role, model: entry.name };
  const res = await apiPost(`/sessions/${encodeURIComponent(getActiveSessionId())}/model`, payload);
  if (!res.ok) {
    showToast(res.data.error || "Failed to switch model", "error");
    return;
  }
  activeModelIndex = index;
  renderModelMenu();
  if (els.activeModel && res.data.active_model) {
    els.activeModel.textContent = res.data.active_model;
  }
  if (els.streamSubtitleModel && res.data.active_model) {
    els.streamSubtitleModel.textContent = res.data.active_model;
  }
  showToast(`Model switched to ${res.data.active_model || entry.name}`, "info");
}

function renderModelMenu() {
  if (!els.modelMenu) return;
  els.modelMenu.innerHTML = "";
  modelEntries.forEach((entry, index) => {
    const li = document.createElement("li");
    li.setAttribute("role", "presentation");
    const btn = document.createElement("button");
    btn.type = "button";
    btn.id = `model-option-${index}`;
    btn.tabIndex = -1;
    btn.className = "composer-select-option";
    btn.setAttribute("role", "option");
    btn.setAttribute("aria-selected", String(index === activeModelIndex));

    const nameSpan = document.createElement("span");
    nameSpan.className = "composer-select-option-name";
    nameSpan.textContent = entry.name;

    const roleSpan = document.createElement("span");
    roleSpan.className = "composer-select-option-role";
    roleSpan.textContent = entry.role;

    btn.appendChild(nameSpan);
    btn.appendChild(roleSpan);
    btn.addEventListener("click", () => selectModelEntry(index));
    li.appendChild(btn);
    els.modelMenu.appendChild(li);
  });

  const active = modelEntries[activeModelIndex];
  if (active && els.modelSelectLabel) {
    els.modelSelectLabel.textContent = `${active.name} (${active.role})`;
  }
  if (!els.modelMenu.classList.contains("hidden") && els.modelSelect) {
    if (modelEntries.length === 0) {
      closeModelMenu();
    } else {
      setActiveDescendant(activeDescendantIndex >= 0 ? activeDescendantIndex : activeModelIndex);
    }
  }
}

export async function refreshModels() {
  if (!els.modelSelect) return;
  try {
    const res = await fetch(`/sessions/${encodeURIComponent(getActiveSessionId())}/models`);
    if (!res.ok) return;
    const data = await res.json();
    modelEntries = Array.isArray(data.models) ? data.models : [];
    const idx = modelEntries.findIndex(
      (entry) => entry.role === data.active_role && entry.name === data.active_model
    );
    activeModelIndex = idx >= 0 ? idx : 0;
    renderModelMenu();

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
  if (bindComposer._bound) return;
  bindComposer._bound = true;
  if (els.btnPlanMode) {
    els.btnPlanMode.addEventListener("click", () => {
      state.planOnly = !state.planOnly;
      if (state.planOnly) state.goalMode = false;
      syncComposerMode();
      showToast(state.planOnly ? "Plan mode enabled (read-only)" : "Agent mode enabled", "info");
    });
  }

  els.composerForm.addEventListener("submit", async (ev) => {
    ev.preventDefault();
    if (state.busy) return;
    const prompt = els.promptInput.value.trim();
    if (!prompt) return;

    setViewingSessionId(null);
    refreshHistory();
    const hadCustomTitle = state.hasCustomTitle;
    const previousTitle = els.conversationTitle ? els.conversationTitle.textContent : "";
    const userCard = appendUserMessage(prompt, true);
    els.promptInput.value = "";
    els.promptInput.style.height = "auto";
    setTurnBusy(true);
    showThinking(
      state.goalMode ? "Starting autonomous goal" : state.planOnly ? "Planning your request" : "Rubik is thinking"
    );

    const endpoint = state.goalMode ? "goals" : "turns";
    const payload = state.goalMode ? { goal: prompt } : { prompt, plan_only: state.planOnly };
    const res = await apiPost(`/sessions/${encodeURIComponent(getActiveSessionId())}/${endpoint}`, payload);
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
      const res = await apiPost(`/sessions/${encodeURIComponent(getActiveSessionId())}/cancel`, {});
      if (!res.ok) {
        els.btnStop.disabled = false;
        showToast(res.data.error || `Cancel failed (${res.status})`, "error");
      }
    });
  }

  if (els.modelSelect && els.modelMenu) {
    els.modelSelect.addEventListener("click", () => {
      if (els.modelMenu.classList.contains("hidden")) {
        openModelMenu();
      } else {
        closeModelMenu();
      }
    });

    els.modelSelect.addEventListener("keydown", (ev) => {
      const isOpen = !els.modelMenu.classList.contains("hidden");
      if (ev.key === "ArrowDown") {
        ev.preventDefault();
        if (!isOpen) openModelMenu();
        else setActiveDescendant(activeDescendantIndex + 1);
      } else if (ev.key === "ArrowUp") {
        ev.preventDefault();
        if (!isOpen) {
          openModelMenu();
          setActiveDescendant(modelEntries.length - 1);
        } else {
          setActiveDescendant(activeDescendantIndex - 1);
        }
      } else if (ev.key === "Home") {
        ev.preventDefault();
        if (!isOpen) openModelMenu();
        setActiveDescendant(0);
      } else if (ev.key === "End") {
        ev.preventDefault();
        if (!isOpen) openModelMenu();
        setActiveDescendant(modelEntries.length - 1);
      } else if (ev.key === "Enter" || ev.key === " ") {
        if (isOpen && activeDescendantIndex >= 0) {
          ev.preventDefault();
          selectModelEntry(activeDescendantIndex);
        }
      } else if (ev.key === "Escape" && isOpen) {
        ev.preventDefault();
        closeModelMenu(true);
      }
    });

    els.modelMenu.addEventListener("keydown", (ev) => {
      if (ev.key === "Escape") {
        ev.preventDefault();
        closeModelMenu(true);
      }
    });

    document.addEventListener("click", (ev) => {
      if (!els.modelSelect.contains(ev.target) && !els.modelMenu.contains(ev.target)) {
        closeModelMenu();
      }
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
