// Conversation timeline: messages, streaming render, thinking indicator, notices.

import { els, state } from "./context.js";
import { COPY_ICON, X_ICON } from "./util.js";
import { showToast } from "./toast.js";
import { renderMarkdown } from "./markdown.js";
import { startSubagentPolling, stopSubagentPolling, isPaneOpen } from "./pane.js";

export function setConversationTitle(text) {
  if (!els.conversationTitle || !text) return;
  const clean = String(text).replace(/\s+/g, " ").trim();
  if (!clean) return;
  els.conversationTitle.textContent = clean.length > 64 ? `${clean.slice(0, 64)}…` : clean;
  state.hasCustomTitle = true;
}

export function isNearBottom() {
  const gap = els.timeline.scrollHeight - els.timeline.scrollTop - els.timeline.clientHeight;
  return gap < 110;
}

export function updateScrollButton() {
  if (!els.btnScrollBottom) return;
  const show = !isNearBottom() && els.timeline.scrollHeight > els.timeline.clientHeight + 120;
  els.btnScrollBottom.classList.toggle("hidden", !show);
}

export function scrollTimeline(force = false) {
  if (force || state.stickToBottom) {
    els.timeline.scrollTop = els.timeline.scrollHeight;
    state.stickToBottom = true;
  }
  updateScrollButton();
}

export function clearTimelineEmpty() {
  const empty = els.timeline.querySelector(".timeline-empty");
  if (empty) empty.remove();
}

export function updateSendState() {
  if (!els.btnSend) return;
  const empty = !els.promptInput || !els.promptInput.value.trim();
  els.btnSend.disabled = state.busy || empty;
}

export function setTurnBusy(busy) {
  state.busy = busy;
  document.querySelectorAll(".history-resume").forEach((btn) => { btn.disabled = busy; });
  document.querySelectorAll(".history-link").forEach((btn) => { btn.disabled = busy; });
  if (els.btnNewSession) els.btnNewSession.disabled = busy;
  updateSendState();
  const sendWasFocused = els.btnSend && document.activeElement === els.btnSend;
  const stopWasFocused = els.btnStop && document.activeElement === els.btnStop;
  els.btnSend.classList.toggle("hidden", busy);
  if (els.btnStop) {
    els.btnStop.disabled = !busy;
    els.btnStop.classList.toggle("hidden", !busy);
  }
  // Hiding the focused Send button would drop focus to <body>; move it to
  // the Stop button that replaces it while busy, and back to the prompt
  // input when the turn ends and Send is hidden no more.
  if (busy && sendWasFocused && els.btnStop && !els.btnStop.disabled) {
    els.btnStop.focus();
  } else if (!busy && stopWasFocused && els.btnStop && document.contains(els.btnStop) &&
             els.promptInput) {
    els.promptInput.focus();
  }
  if (!busy) hideThinking();
  // Keep polling while the Subagents tab is visible: background
  // subagents outlive the turn and would otherwise show a stale state.
  const watchingSubagents = isPaneOpen() && state.paneTab === "subagents";
  if (!busy && !watchingSubagents) stopSubagentPolling();
  if (busy) startSubagentPolling();
}

export function showThinking(label) {
  hideThinking();
  clearTimelineEmpty();
  const row = document.createElement("div");
  row.className = "thinking-row";
  // No nested aria-live: the timeline (role="log") already announces additions.
  row.innerHTML = `<span class="thinking-dots" aria-hidden="true"><span></span><span></span><span></span></span><span class="thinking-label"></span>`;
  row.querySelector(".thinking-label").textContent = label || "Rubik is thinking";
  els.timeline.appendChild(row);
  state.thinkingEl = row;
  scrollTimeline();
}

export function hideThinking() {
  if (state.thinkingEl) {
    state.thinkingEl.remove();
    state.thinkingEl = null;
  }
}

export function hideTranscriptLoading() {
  if (state.transcriptLoadingEl) {
    state.transcriptLoadingEl.remove();
    state.transcriptLoadingEl = null;
  }
}

export function showTranscriptLoading() {
  hideTranscriptLoading();
  clearTimelineEmpty();
  const row = document.createElement("div");
  row.className = "thinking-row transcript-loading-row";
  // No nested aria-live: the timeline (role="log") already announces additions.
  row.innerHTML = `<span class="thinking-dots" aria-hidden="true"><span></span><span></span><span></span></span><span class="thinking-label"></span>`;
  row.querySelector(".thinking-label").textContent = "Loading conversation…";
  els.timeline.appendChild(row);
  state.transcriptLoadingEl = row;
  scrollTimeline(true);
}

export function addMessageActions(card, rawText) {
  if (!card || card.querySelector(".message-actions")) return;
  const actions = document.createElement("div");
  actions.className = "message-actions";
  const btn = document.createElement("button");
  btn.type = "button";
  btn.className = "message-action-btn";
  btn.innerHTML = `${COPY_ICON}<span>Copy</span>`;
  btn.addEventListener("click", async () => {
    try {
      await navigator.clipboard.writeText(rawText || "");
      btn.querySelector("span").textContent = "Copied";
      window.setTimeout(() => { btn.querySelector("span").textContent = "Copy"; }, 1600);
    } catch (_err) {
      showToast("Clipboard unavailable", "error");
    }
  });
  actions.appendChild(btn);
  card.appendChild(actions);
}

export function appendUserMessage(prompt, forceScroll = true) {
  clearTimelineEmpty();
  if (!state.hasCustomTitle) setConversationTitle(prompt);
  const card = document.createElement("article");
  card.className = "message message-user";
  card.innerHTML = `<div class="message-role">You</div><div class="message-body"></div>`;
  card.querySelector(".message-body").innerHTML = renderMarkdown(prompt);
  els.timeline.appendChild(card);
  addMessageActions(card, prompt);
  scrollTimeline(forceScroll);
  return card;
}

export function ensureAssistantMessage() {
  if (state.currentAssistantEl) return state.currentAssistantEl;
  hideThinking();
  clearTimelineEmpty();

  const card = document.createElement("article");
  card.className = "message message-assistant";
  // Streaming body lives outside the timeline live region until finalize:
  // mutations here must not make role="log" re-announce partial text.
  card.innerHTML = `<div class="message-role">Rubik</div><div class="message-body" aria-live="off"></div>`;
  els.timeline.appendChild(card);
  state.currentAssistantEl = card;
  state.currentAssistantText = "";
  return card;
}

// Full re-parse is O(n^2) over a long stream. Keep short replies at
// every animation frame, but throttle long ones to ~8 renders/sec.
const STREAM_SHORT_LIMIT = 4000;
const STREAM_LONG_INTERVAL_MS = 120;

function streamRenderIntervalMs() {
  return String(state.currentAssistantText || "").length > STREAM_SHORT_LIMIT
    ? STREAM_LONG_INTERVAL_MS
    : 0;
}

export function renderStreamingMessage() {
  const card = state.currentAssistantEl;
  if (!card || !card.isConnected) return;
  const body = card.querySelector(".message-body");
  if (!body) return;
  body.innerHTML = renderMarkdown(state.currentAssistantText);
  state.streamLastRenderAt = Date.now();
  scrollTimeline();
}

// Single announcement point: restores the body to the timeline live
// region and renders the final markdown once. Call before detaching
// state.currentAssistantEl (chunk_end / turn_completed / cancelled / error).
export function finalizeStreamingMessage() {
  cancelScheduledStreamingRender();
  const card = state.currentAssistantEl;
  if (!card || !card.isConnected) return;
  const body = card.querySelector(".message-body");
  if (body) body.removeAttribute("aria-live");
  renderStreamingMessage();
}

export function cancelScheduledStreamingRender() {
  if (state.streamRafId !== null) {
    if (typeof window.cancelAnimationFrame === "function") {
      window.cancelAnimationFrame(state.streamRafId);
    }
    state.streamRafId = null;
  }
  if (state.streamTimerId !== null) {
    window.clearTimeout(state.streamTimerId);
    state.streamTimerId = null;
  }
}

export function flushStreamingRender() {
  cancelScheduledStreamingRender();
  renderStreamingMessage();
}

export function scheduleStreamingRender() {
  if (typeof window.requestAnimationFrame !== "function") {
    renderStreamingMessage();
    return;
  }
  if (state.streamRafId !== null || state.streamTimerId !== null) return;
  const intervalMs = streamRenderIntervalMs();
  const waitMs = intervalMs - (Date.now() - state.streamLastRenderAt);
  if (waitMs > 0) {
    // Long output: coalesce chunks for up to STREAM_LONG_INTERVAL_MS
    // instead of a full markdown re-parse on every frame.
    state.streamTimerId = window.setTimeout(() => {
      state.streamTimerId = null;
      scheduleStreamingRender();
    }, waitMs);
    return;
  }
  const rafId = window.requestAnimationFrame(() => {
    if (state.streamRafId === rafId) state.streamRafId = null;
    renderStreamingMessage();
  });
  state.streamRafId = rafId;
}

export function appendNotice(text, kind) {
  clearTimelineEmpty();
  const div = document.createElement("div");
  div.className = `notice notice-${kind}`;
  const span = document.createElement("span");
  span.textContent = text;
  div.appendChild(span);
  if (kind === "error" || kind === "warning") {
    const dismiss = document.createElement("button");
    dismiss.type = "button";
    dismiss.className = "btn-icon btn-icon-xs notice-dismiss";
    dismiss.setAttribute("aria-label", "Dismiss notification");
    dismiss.innerHTML = X_ICON;
    dismiss.addEventListener("click", () => div.remove());
    div.appendChild(dismiss);
  }
  els.timeline.appendChild(div);
  scrollTimeline();
}

export function setGreeting() {
  if (!els.emptyGreeting) return;
  const hour = new Date().getHours();
  if (hour < 12) els.emptyGreeting.textContent = "Good morning";
  else if (hour < 18) els.emptyGreeting.textContent = "Good afternoon";
  else els.emptyGreeting.textContent = "Good evening";
}

export function bindTimeline() {
  if (bindTimeline._bound) return;
  bindTimeline._bound = true;
  els.timeline.addEventListener("scroll", () => {
    state.stickToBottom = isNearBottom();
    updateScrollButton();
  });

  if (els.btnScrollBottom) {
    els.btnScrollBottom.addEventListener("click", () => scrollTimeline(true));
  }

  // Event delegation for Copy buttons on code blocks
  els.timeline.addEventListener("click", async (ev) => {
    const btn = ev.target.closest('button[data-copy-code="true"]');
    if (!btn) return;
    const block = btn.closest(".code-block");
    const codeEl = block ? block.querySelector("pre code") : null;
    if (!codeEl) return;

    try {
      await navigator.clipboard.writeText(codeEl.textContent || "");
      btn.textContent = "Copied";
      btn.classList.add("copied");
      window.setTimeout(() => {
        btn.textContent = "Copy";
        btn.classList.remove("copied");
      }, 1600);
    } catch (_err) {
      showToast("Clipboard unavailable", "error");
    }
  });

  // Event delegation for suggestion cards (static hero and JS-injected empty hero)
  els.timeline.addEventListener("click", (ev) => {
    const card = ev.target.closest(".suggestion-card");
    if (!card) return;
    const prompt = card.getAttribute("data-prompt") || "";
    if (!els.promptInput) return;
    els.promptInput.value = prompt;
    els.promptInput.dispatchEvent(new Event("input"));
    els.promptInput.focus();
    const end = els.promptInput.value.length;
    els.promptInput.setSelectionRange(end, end);
  });
}
