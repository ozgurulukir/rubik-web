// Composer: hx-post submit, plan/goal mode, accessible model combobox, stop, auto-grow.

import { els, state } from "./context.js";
import { showToast } from "./toast.js";
import { appendUserMessage, setTurnBusy, showThinking, appendNotice, updateSendState } from "./timeline.js";
import { refreshHistory, setViewingSessionId } from "./sessions.js";
import { syncComposerMode } from "./goal.js";

let activeDescendantIndex = -1;
let pendingSubmit = null;

function modelOptions() {
  return els.modelMenu ? Array.from(els.modelMenu.querySelectorAll(".composer-select-option")) : [];
}

function selectedModelIndex(items) {
  const idx = items.findIndex((btn) => btn.getAttribute("aria-selected") === "true");
  return idx >= 0 ? idx : 0;
}

function closeModelMenu(restoreFocus = false) {
  if (!els.modelMenu || !els.modelSelect) return;
  if (els.modelMenu.classList.contains("hidden")) return;
  els.modelMenu.classList.add("hidden");
  els.modelSelect.setAttribute("aria-expanded", "false");
  els.modelSelect.removeAttribute("aria-activedescendant");
  activeDescendantIndex = -1;
  if (restoreFocus) els.modelSelect.focus();
}

function scrollModelOptionIntoView(menu, activeEl) {
  if (menu.getClientRects().length === 0) return;
  const menuRect = menu.getBoundingClientRect();
  const itemRect = activeEl.getBoundingClientRect();
  const style = window.getComputedStyle(menu);
  const padTop = parseFloat(style.paddingTop) || 0;
  const padBottom = parseFloat(style.paddingBottom) || 0;
  const visibleTop = menuRect.top + menu.clientTop + padTop;
  const visibleBottom = menuRect.top + menu.clientTop + menu.clientHeight - padBottom;
  // Scroll only #model-menu so keyboard navigation never scrolls .workspace-shell.
  if (itemRect.top < visibleTop) {
    menu.scrollTop = Math.max(0, menu.scrollTop - (visibleTop - itemRect.top));
  } else if (itemRect.bottom > visibleBottom) {
    menu.scrollTop += itemRect.bottom - visibleBottom;
  }
}

function setActiveDescendant(idx) {
  if (!els.modelMenu || !els.modelSelect) return;
  const items = modelOptions();
  if (items.length === 0) return;
  activeDescendantIndex = ((idx % items.length) + items.length) % items.length;
  items.forEach((btn, i) => {
    btn.classList.toggle("is-active", i === activeDescendantIndex);
  });
  const activeEl = items[activeDescendantIndex];
  if (activeEl.id) els.modelSelect.setAttribute("aria-activedescendant", activeEl.id);
  scrollModelOptionIntoView(els.modelMenu, activeEl);
}

function openModelMenu() {
  if (!els.modelMenu || !els.modelSelect) return;
  const items = modelOptions();
  if (items.length === 0) return;
  els.modelMenu.classList.remove("hidden");
  els.modelSelect.setAttribute("aria-expanded", "true");
  setActiveDescendant(selectedModelIndex(items));
}

function selectModelEntry(index) {
  const items = modelOptions();
  const target = items[index];
  if (!target) return;
  closeModelMenu(true);
  target.click();
}

function rollbackPendingSubmit(errorMessage) {
  if (!pendingSubmit) return;
  const { userCard, prompt, hadCustomTitle, previousTitle } = pendingSubmit;
  pendingSubmit = null;
  if (userCard) userCard.remove();
  if (!hadCustomTitle) {
    state.hasCustomTitle = false;
    if (els.conversationTitle) {
      els.conversationTitle.textContent = previousTitle;
      els.conversationTitle.dataset.hasCustomTitle = "false";
    }
  }
  if (els.promptInput) {
    els.promptInput.value = prompt;
    els.promptInput.dispatchEvent(new Event("input"));
  }
  setTurnBusy(false);
  if (errorMessage) appendNotice(errorMessage, "error");
}

export function resetComposerState() {
  pendingSubmit = null;
  activeDescendantIndex = -1;
}

export function refreshModels() {
  document.dispatchEvent(new CustomEvent("rubik:refresh-models"));
}

function bindDocumentComposerHooks() {
  if (bindDocumentComposerHooks._bound) return;
  bindDocumentComposerHooks._bound = true;

  document.addEventListener("click", (ev) => {
    if (!els.modelSelect || !els.modelMenu) return;
    if (!els.modelSelect.contains(ev.target) && !els.modelMenu.contains(ev.target)) {
      closeModelMenu();
    }
  });

  document.addEventListener("htmx:before:request", (ev) => {
    const src = ev && ev.detail && ev.detail.ctx && ev.detail.ctx.sourceElement;
    if (!src || src.id !== "composer-form") return;
    if (state.busy) {
      ev.preventDefault();
      return;
    }
    const prompt = els.promptInput ? els.promptInput.value.trim() : "";
    if (!prompt) {
      ev.preventDefault();
      return;
    }

    syncComposerMode();
    setViewingSessionId(null);
    refreshHistory();
    pendingSubmit = {
      prompt,
      hadCustomTitle: state.hasCustomTitle,
      previousTitle: els.conversationTitle ? els.conversationTitle.textContent : "",
      userCard: appendUserMessage(prompt, true)
    };
    if (els.promptInput) {
      els.promptInput.value = "";
      els.promptInput.style.height = "auto";
    }
    setTurnBusy(true);
    showThinking(
      state.goalMode ? "Starting autonomous goal" : state.planOnly ? "Planning your request" : "Rubik is thinking"
    );
  });

  document.addEventListener("rubik:turn-accepted", () => {
    pendingSubmit = null;
  });

  document.addEventListener("rubik:turn-rejected", (ev) => {
    const detail = ev && ev.detail ? ev.detail : {};
    rollbackPendingSubmit(detail.error || "Request failed");
  });

  document.addEventListener("htmx:response:error", (ev) => {
    const ctx = ev && ev.detail && ev.detail.ctx;
    const src = ctx && ctx.sourceElement;
    if (!src || src.id !== "composer-form" || !pendingSubmit) return;
    const headers = ctx.response && ctx.response.headers;
    const triggerHeader = headers && typeof headers.get === "function" ? (headers.get("hx-trigger") || "") : "";
    if (triggerHeader.includes("rubik:turn-rejected")) return;
    const status = ctx.response && ctx.response.status;
    rollbackPendingSubmit(status ? `Request failed (${status})` : "Network error — server unreachable.");
  });

  document.addEventListener("htmx:error", (ev) => {
    const src = ev && ev.detail && ev.detail.ctx && ev.detail.ctx.sourceElement;
    if (src && src.id === "composer-form" && pendingSubmit) {
      rollbackPendingSubmit("Network error — server unreachable.");
    }
  });

  document.addEventListener("htmx:finally:request", (ev) => {
    const src = ev && ev.detail && ev.detail.ctx && ev.detail.ctx.sourceElement;
    if (!src || src.id !== "composer-form") return;
    // htmx re-enables hx-disable elements synchronously after htmx:finally:request.
    queueMicrotask(() => {
      if (state.busy) updateSendState();
    });
  });

  document.addEventListener("rubik:model-switched", () => {
    closeModelMenu(true);
  });

  document.addEventListener("rubik:turn-cancel-result", (ev) => {
    const cancelled = ev && ev.detail && ev.detail.cancelled;
    if (cancelled === false && els.btnStop) els.btnStop.disabled = false;
  });

  document.addEventListener("htmx:after:swap", (ev) => {
    const target = ev?.detail?.ctx?.target;
    if (!(target instanceof Element) || target.id !== "model-menu") return;
    if (els.modelMenu && !els.modelMenu.classList.contains("hidden")) {
      const items = modelOptions();
      if (items.length === 0) closeModelMenu();
      else setActiveDescendant(activeDescendantIndex >= 0 ? activeDescendantIndex : selectedModelIndex(items));
    }
  });
}

export function bindComposer() {
  bindDocumentComposerHooks();

  if (els.btnPlanMode && els.btnPlanMode.dataset.rubikBound !== "true") {
    els.btnPlanMode.dataset.rubikBound = "true";
    els.btnPlanMode.addEventListener("click", () => {
      state.planOnly = !state.planOnly;
      if (state.planOnly) state.goalMode = false;
      syncComposerMode();
      showToast(state.planOnly ? "Plan mode enabled (read-only)" : "Agent mode enabled", "info");
    });
  }

  if (els.promptInput && els.promptInput.dataset.rubikComposerBound !== "true") {
    els.promptInput.dataset.rubikComposerBound = "true";
    els.promptInput.addEventListener("keydown", (ev) => {
      if (ev.isComposing || ev.keyCode === 229) return;
      if (ev.key === "Enter" && !ev.shiftKey) {
        ev.preventDefault();
        if (els.composerForm) els.composerForm.requestSubmit();
      }
    });

    const autoGrow = () => {
      els.promptInput.style.height = "auto";
      els.promptInput.style.height = `${Math.min(els.promptInput.scrollHeight, 200)}px`;
    };
    els.promptInput.addEventListener("input", () => {
      autoGrow();
      updateSendState();
    });
  }

  if (els.modelSelect && els.modelMenu && els.modelSelect.dataset.rubikBound !== "true") {
    els.modelSelect.dataset.rubikBound = "true";
    els.modelSelect.addEventListener("click", () => {
      if (els.modelMenu.classList.contains("hidden")) openModelMenu();
      else closeModelMenu();
    });

    els.modelSelect.addEventListener("keydown", (ev) => {
      const isOpen = !els.modelMenu.classList.contains("hidden");
      const items = modelOptions();
      if (ev.key === "ArrowDown") {
        ev.preventDefault();
        if (!isOpen) openModelMenu();
        else setActiveDescendant(activeDescendantIndex + 1);
      } else if (ev.key === "ArrowUp") {
        ev.preventDefault();
        if (!isOpen) {
          openModelMenu();
          setActiveDescendant(items.length - 1);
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
        setActiveDescendant(items.length - 1);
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
  }
}
