// Transcript rendering for hydrated / viewed sessions.

import { els, state, emptyHeroTemplate } from "./context.js";
import { cancelScheduledStreamingRender, hideTranscriptLoading, setConversationTitle, appendUserMessage, addMessageActions, scrollTimeline } from "./timeline.js";
import { renderMarkdown } from "./markdown.js";
import { upsertToolCard } from "./tools.js";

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

export function renderTranscriptMessages(messages) {
  cancelScheduledStreamingRender();
  hideTranscriptLoading();
  state.currentAssistantEl = null;
  state.currentAssistantText = "";
  state.toolCards.clear();
  state.runningTools = [];
  state.approvalCards.clear();
  els.timeline.innerHTML = "";

  const displayable = messages.filter((m) => (
    ((m.role === "user" || m.role === "assistant") && (m.content || "").trim()) ||
    ((m.role === "tool_call" || m.role === "tool_result") && m.tool)
  ));
  if (displayable.length === 0) {
    els.timeline.appendChild(buildEmptyTranscriptHero());
    els.conversationTitle.textContent = "New conversation";
    state.hasCustomTitle = false;
    return;
  }

  const firstUser = displayable.find((m) => m.role === "user");
  if (firstUser) {
    setConversationTitle(firstUser.content);
  } else {
    els.conversationTitle.textContent = "New conversation";
    state.hasCustomTitle = false;
  }

  displayable.forEach((msg) => {
    if (msg.role === "user") {
      appendUserMessage(msg.content || "", false);
    } else if (msg.role === "assistant") {
      const card = document.createElement("article");
      card.className = "message message-assistant";
      card.innerHTML = `<div class="message-role">Rubik</div><div class="message-body"></div>`;
      card.querySelector(".message-body").innerHTML = renderMarkdown(msg.content || "");
      els.timeline.appendChild(card);
      addMessageActions(card, msg.content || "");
    } else if (msg.role === "tool_call") {
      upsertToolCard({ tool: msg.tool, call_id: msg.call_id, args: msg.args }, false);
    } else if (msg.role === "tool_result") {
      upsertToolCard({ tool: msg.tool, call_id: msg.call_id, status: msg.status, output: msg.output }, true);
    }
  });
  scrollTimeline(true);
}
