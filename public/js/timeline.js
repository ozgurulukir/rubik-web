// Conversation timeline: rAF streaming render, auto-scroll, thinking indicator, ERB messages/notices.

import { els, state, getActiveSessionId, getCsrfToken } from "./context.js";
import { COPY_ICON } from "./util.js";
import { showToast } from "./toast.js";
import { renderMarkdown } from "./markdown.js";
import { enhanceMarkdownBlocks } from "./transcript.js";

export function setConversationTitle(text) {
  if (!els.conversationTitle || !text) return;
  const clean = String(text).replace(/\s+/g, " ").trim();
  if (!clean) return;
  els.conversationTitle.textContent = clean.length > 64 ? `${clean.slice(0, 64)}…` : clean;
  els.conversationTitle.dataset.hasCustomTitle = "true";
  state.hasCustomTitle = true;
}

export function isNearBottom() {
  if (!els.timeline) return true;
  const gap = els.timeline.scrollHeight - els.timeline.scrollTop - els.timeline.clientHeight;
  return gap < 110;
}

export function updateScrollButton() {
  if (!els.btnScrollBottom || !els.timeline) return;
  const show = !isNearBottom() && els.timeline.scrollHeight > els.timeline.clientHeight + 120;
  els.btnScrollBottom.classList.toggle("hidden", !show);
}

export function scrollTimeline(force = false) {
  if (!els.timeline) return;
  if (force || state.stickToBottom) {
    els.timeline.scrollTop = els.timeline.scrollHeight;
    state.stickToBottom = true;
  }
  updateScrollButton();
}

export function clearTimelineEmpty() {
  if (!els.timeline) return;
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
  if (els.btnSend) els.btnSend.classList.toggle("hidden", busy);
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
}

export function showThinking(label) {
  hideThinking();
  clearTimelineEmpty();
  if (!els.timeline) return;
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
  if (!els.timeline) return;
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

async function hydrateMessagePartial(placeholder, payload, forceScroll = false) {
  const activeSessionId = getActiveSessionId();
  if (!activeSessionId || !placeholder || !placeholder.isConnected) return;
  try {
    const res = await fetch(`/sessions/${encodeURIComponent(activeSessionId)}/partials/message`, {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        "X-CSRF-Token": getCsrfToken()
      },
      body: JSON.stringify(payload)
    });
    if (!res.ok || !placeholder.isConnected) return;
    const html = await res.text();
    if (!placeholder.isConnected) return;
    const template = document.createElement("template");
    template.innerHTML = html.trim();
    const next = template.content.firstElementChild;
    if (!next) return;
    placeholder.replaceWith(next);
    enhanceMarkdownBlocks(next.parentElement || next);
    if (window.htmx && typeof window.htmx.process === "function") {
      window.htmx.process(next);
    }
    scrollTimeline(forceScroll);
  } catch (_err) {
    // Keep placeholder text visible if partial fetch fails transiently.
  }
}

export function appendUserMessage(prompt, forceScroll = true) {
  clearTimelineEmpty();
  if (!state.hasCustomTitle) setConversationTitle(prompt);
  const placeholder = document.createElement("article");
  placeholder.className = "message message-user";
  const body = document.createElement("div");
  body.className = "message-body";
  body.textContent = prompt;
  placeholder.appendChild(body);
  if (els.timeline) els.timeline.appendChild(placeholder);
  scrollTimeline(forceScroll);
  hydrateMessagePartial(placeholder, { role: "user", content: prompt }, forceScroll);
  return placeholder;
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
  if (els.timeline) els.timeline.appendChild(card);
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
  const placeholder = document.createElement("div");
  placeholder.className = `notice notice-${kind || "info"}`;
  const span = document.createElement("span");
  span.textContent = text;
  placeholder.appendChild(span);
  if (els.timeline) els.timeline.appendChild(placeholder);
  scrollTimeline();
  hydrateMessagePartial(placeholder, { role: "notice", content: text, kind: kind || "info" }, false);
  return placeholder;
}

export function setGreeting() {
  if (!els.emptyGreeting) return;
  const hour = new Date().getHours();
  if (hour < 12) els.emptyGreeting.textContent = "Good morning";
  else if (hour < 18) els.emptyGreeting.textContent = "Good afternoon";
  else els.emptyGreeting.textContent = "Good evening";
}

export function bindTimeline() {
  if (els.timeline && els.timeline.dataset.rubikTimelineBound !== "true") {
    els.timeline.dataset.rubikTimelineBound = "true";
    els.timeline.addEventListener("scroll", () => {
      state.stickToBottom = isNearBottom();
      updateScrollButton();
    });

    // Event delegation for Copy buttons on code blocks
    els.timeline.addEventListener("click", async (ev) => {
      const dismissBtn = ev.target.closest(".notice-dismiss");
      if (dismissBtn) {
        const notice = dismissBtn.closest(".notice");
        if (notice) notice.remove();
        return;
      }

      const btn = ev.target.closest('button[data-copy-code="true"]');
      if (btn) {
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
        return;
      }

      const card = ev.target.closest(".suggestion-card");
      if (!card || !els.promptInput) return;
      const prompt = card.getAttribute("data-prompt") || "";
      els.promptInput.value = prompt;
      els.promptInput.dispatchEvent(new Event("input"));
      els.promptInput.focus();
      const end = els.promptInput.value.length;
      els.promptInput.setSelectionRange(end, end);
    });
  }

  if (els.btnScrollBottom && els.btnScrollBottom.dataset.rubikBound !== "true") {
    els.btnScrollBottom.dataset.rubikBound = "true";
    els.btnScrollBottom.addEventListener("click", () => scrollTimeline(true));
  }
}