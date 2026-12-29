// Transcript rendering via ERB partials with post-swap marked/highlight.js hook.

import { els, state, getActiveSessionId, emptyHeroTemplate } from "./context.js";
import { cancelScheduledStreamingRender, hideTranscriptLoading, addMessageActions, scrollTimeline } from "./timeline.js";
import { renderMarkdown } from "./markdown.js";

export function enhanceMarkdownBlocks(root) {
  if (!root || typeof root.querySelectorAll !== "function") return;
  root.querySelectorAll('[data-markdown-raw="true"]').forEach((el) => {
    const raw = el.textContent || "";
    el.removeAttribute("data-markdown-raw");
    el.innerHTML = renderMarkdown(raw);
    const card = el.closest(".message");
    if (card) addMessageActions(card, raw);
  });
}

export function buildEmptyTranscriptHero(keepTitle = false) {
  const wrap = document.createElement("div");
  wrap.className = "timeline-empty";
  if (emptyHeroTemplate) {
    const hero = emptyHeroTemplate.cloneNode(true);
    const title = hero.querySelector(".empty-title");
    if (title && !keepTitle) {
      title.textContent = "No messages in this session yet";
    }
    if (title) title.removeAttribute("id");
    wrap.appendChild(hero);
    return wrap;
  }
  wrap.innerHTML = `
    <div class="empty-hero">
      <h2 class="empty-title">No messages in this session yet</h2>
      <p class="empty-subtitle">This conversation has no messages yet. Ask Rubik something to get started.</p>
      <div class="empty-suggestions">
        <button type="button" class="suggestion-card" data-prompt="Summarize the architecture and key files in this repository.">
          <span class="suggestion-title">Explain the project</span>
          <span class="suggestion-desc">What each part does and how it fits together</span>
        </button>
      </div>
    </div>`;
  return wrap;
}

export function restoreEmptyHeroIfTimelineEmpty() {
  if (!els.timeline || els.timeline.children.length > 0) return;
  els.timeline.appendChild(buildEmptyTranscriptHero(true));
}

export async function loadTranscriptPartial(targetSessionId, { isStale = () => false, keepEmptyHero = false } = {}) {
  const activeSessionId = getActiveSessionId();
  if (!activeSessionId || !els.timeline) return false;
  const target = targetSessionId || activeSessionId;
  const url = target === activeSessionId
    ? `/sessions/${encodeURIComponent(activeSessionId)}/partials/transcript`
    : `/sessions/${encodeURIComponent(activeSessionId)}/partials/transcript?target=${encodeURIComponent(target)}`;

  const res = await fetch(url, { headers: { Accept: "text/html" } });
  if (isStale()) return false;
  if (!res.ok) return false;

  const html = await res.text();
  if (isStale()) return false;
  if (keepEmptyHero && html.includes('class="timeline-empty"')) return true;

  cancelScheduledStreamingRender();
  hideTranscriptLoading();
  state.currentAssistantEl = null;
  state.currentAssistantText = "";
  state.toolCards.clear();
  state.runningTools = [];
  state.approvalCards.clear();

  if (window.htmx && typeof window.htmx.swap === "function") {
    await window.htmx.swap({ target: els.timeline, text: html, swap: "innerHTML" });
  } else {
    els.timeline.innerHTML = html;
  }

  const titleEl = document.getElementById("conversation-title");
  state.hasCustomTitle = Boolean(titleEl && titleEl.dataset.hasCustomTitle === "true");
  enhanceMarkdownBlocks(els.timeline);
  scrollTimeline(true);
  return true;
}