(() => {
  "use strict";

  const THEME_STORAGE_KEY = "rubik-web-theme";
  const THEME_ICON_SUN = '<svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" aria-hidden="true"><circle cx="12" cy="12" r="4"/><path d="M12 2v2M12 20v2M4.9 4.9l1.4 1.4M17.7 17.7l1.4 1.4M2 12h2M20 12h2M4.9 19.1l1.4-1.4M17.7 6.3l1.4-1.4"/></svg>';
  const THEME_ICON_MOON = '<svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M21 12.8A9 9 0 1 1 11.2 3a7 7 0 0 0 9.8 9.8z"/></svg>';
  const CHEVRON_ICON = '<svg class="tool-chevron" width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="m9 18 6-6-6-6"/></svg>';
  const CHECK_ICON = '<svg width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.4" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M20 6 9 17l-5-5"/></svg>';
  const X_ICON = '<svg width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M18 6 6 18M6 6l12 12"/></svg>';
  const COPY_ICON = '<svg width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><rect x="9" y="9" width="12" height="12" rx="2"/><path d="M5 15H4a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h9a2 2 0 0 1 2 2v1"/></svg>';
  const TRASH_ICON = '<svg width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M3 6h18"/><path d="M8 6V4a2 2 0 0 1 2-2h4a2 2 0 0 1 2 2v2"/><path d="M19 6v14a2 2 0 0 1-2 2H7a2 2 0 0 1-2-2V6"/></svg>';
  const SIDEBAR_STORAGE_KEY = "rubik-web-sidebar-collapsed";

  const appEl = document.getElementById("app");
  if (!appEl) return;

  const sessionId = appEl.dataset.sessionId;
  const csrfMeta = document.querySelector('meta[name="csrf-token"]');
  const csrfToken = csrfMeta ? csrfMeta.getAttribute("content") : "";

  const els = {
    sidebarBackdrop: document.getElementById("sidebar-backdrop"),
    btnMenu: document.getElementById("btn-menu"),
    btnCollapseSidebar: document.getElementById("btn-collapse-sidebar"),
    btnNewSession: document.getElementById("btn-new-session"),
    conversationTitle: document.getElementById("conversation-title"),
    sseStatus: document.getElementById("sse-status"),
    dirtyCount: document.getElementById("dirty-count"),
    dirtyList: document.getElementById("dirty-files-list"),
    diffFileCount: document.getElementById("diff-file-count"),
    diffToggleCount: document.getElementById("diff-toggle-count"),
    diffFilesStrip: document.getElementById("diff-files-strip"),
    timeline: document.getElementById("timeline"),
    btnScrollBottom: document.getElementById("btn-scroll-bottom"),
    composerForm: document.getElementById("composer-form"),
    promptInput: document.getElementById("prompt-input"),
    btnPlanMode: document.getElementById("btn-plan-mode"),
    composerHint: document.getElementById("composer-hint"),
    btnSend: document.getElementById("btn-send"),
    btnStop: document.getElementById("btn-stop"),
    btnToggleDiff: document.getElementById("btn-toggle-diff"),
    btnCloseDiff: document.getElementById("btn-close-diff"),
    btnUnified: document.getElementById("btn-diff-unified"),
    btnSbs: document.getElementById("btn-diff-sbs"),
    btnApplyAll: document.getElementById("btn-apply-all"),
    btnDiscardAll: document.getElementById("btn-discard-all"),
    conflictBanner: document.getElementById("conflict-banner"),
    conflictList: document.getElementById("conflict-list"),
    btnForceApply: document.getElementById("btn-force-apply"),
    btnCancelConflict: document.getElementById("btn-cancel-conflict"),
    diffViewer: document.getElementById("diff-viewer"),
    activeModel: document.getElementById("active-model"),
    streamSubtitleModel: document.getElementById("stream-subtitle-model"),
    modelSelect: document.getElementById("model-select"),
    historyList: document.getElementById("session-history-list"),
    subagentsGroup: document.getElementById("sidebar-subagents-group"),
    subagentCount: document.getElementById("subagent-count"),
    subagentList: document.getElementById("subagent-activity-list"),
    btnThemeToggle: document.getElementById("btn-theme-toggle"),
    toastContainer: document.getElementById("toast-container"),
    historySearch: document.getElementById("history-search"),
    stagedGroup: document.getElementById("sidebar-staged-group"),
    diffStats: document.getElementById("diff-stats"),
    emptyGreeting: document.getElementById("empty-greeting"),
    btnOpenPalette: document.getElementById("btn-open-palette"),
    palette: document.getElementById("command-palette"),
    paletteInput: document.getElementById("palette-input"),
    paletteList: document.getElementById("palette-list")
  };

  const state = {
    diffFormat: "line-by-line",
    lastDiff: "",
    dirtyFiles: [],
    subagents: [],
    eventSource: null,
    currentAssistantEl: null,
    currentAssistantText: "",
    toolCards: new Map(),
    runningTools: [],
    approvalCards: new Map(),
    busy: false,
    planOnly: false,
    stickToBottom: true,
    hasCustomTitle: false,
    resumedFrom: null,
    allSessions: [],
    historyQuery: "",
    viewingSessionId: null,
    paletteItems: [],
    paletteIndex: 0,
    paletteReturnFocus: null,
    thinkingEl: null,
    diffAutoOpenPending: false,
    streamRafId: null,
    lastDiffFormat: null,
    sseDisconnected: false,
    historySearchTimer: null,
    transcriptLoadingEl: null,
    transcriptRequestId: 0,
    bufferEtag: null
  };

  const emptyHeroTemplate = document.querySelector(".empty-hero");

  const DEFAULT_COMPOSER_HINT = els.composerHint ? els.composerHint.textContent : "";

  function escapeHtml(str) {
    return String(str)
      .replace(/&/g, "&amp;")
      .replace(/</g, "&lt;")
      .replace(/>/g, "&gt;")
      .replace(/"/g, "&quot;")
      .replace(/'/g, "&#39;");
  }

  function prefersReducedMotion() {
    return typeof window.matchMedia === "function" &&
      window.matchMedia("(prefers-reduced-motion: reduce)").matches;
  }

  function sanitizeUrl(href) {
    if (!href) return "";
    const trimmed = String(href).trim();
    if (/^\/\//.test(trimmed)) return "";
    if (/^(https?:|mailto:|\/|#)/i.test(trimmed)) return trimmed;
    return "";
  }

  function showToast(message, kind = "info") {
    if (!els.toastContainer) return;
    const toast = document.createElement("div");
    toast.className = `toast toast-${kind}`;
    const label = document.createElement("span");
    label.className = "toast-message";
    label.textContent = message;
    toast.appendChild(label);
    let dismissed = false;
    let timer = null;
    const dismissToast = () => {
      if (dismissed) return;
      dismissed = true;
      if (timer !== null) window.clearTimeout(timer);
      toast.classList.add("toast-leaving");
      window.setTimeout(() => toast.remove(), prefersReducedMotion() ? 0 : 180);
    };
    const dismissBtn = document.createElement("button");
    dismissBtn.type = "button";
    dismissBtn.className = "toast-dismiss";
    dismissBtn.setAttribute("aria-label", "Dismiss notification");
    dismissBtn.innerHTML = X_ICON;
    dismissBtn.addEventListener("click", dismissToast);
    toast.appendChild(dismissBtn);
    els.toastContainer.appendChild(toast);
    timer = window.setTimeout(dismissToast, 3000);
  }

  function setConversationTitle(text) {
    if (!els.conversationTitle || !text) return;
    const clean = String(text).replace(/\s+/g, " ").trim();
    if (!clean) return;
    els.conversationTitle.textContent = clean.length > 64 ? `${clean.slice(0, 64)}…` : clean;
    state.hasCustomTitle = true;
  }

  function renderMarkdown(markdownText) {
    const raw = String(markdownText || "");
    if (!window.marked) {
      return `<pre>${escapeHtml(raw)}</pre>`;
    }

    const renderer = new window.marked.Renderer();
    renderer.html = (token) => escapeHtml(typeof token === "string" ? token : token.text || "");
    renderer.link = (token) => {
      const rawHref = typeof token === "object" ? token.href : token;
      const rawText = typeof token === "object" ? token.text : "";
      const href = sanitizeUrl(rawHref);
      const label = escapeHtml(rawText || href);
      if (!href) return label;
      return `<a href="${escapeHtml(href)}" rel="noopener noreferrer" target="_blank">${label}</a>`;
    };
    renderer.image = (token) => {
      const rawHref = typeof token === "object" ? token.href : token;
      const rawAlt = typeof token === "object" ? token.text : "";
      const src = sanitizeUrl(rawHref);
      const alt = escapeHtml(rawAlt || "");
      if (!src) return alt;
      return `<img src="${escapeHtml(src)}" alt="${alt}" loading="lazy">`;
    };
    renderer.code = (token) => {
      const code = typeof token === "string" ? token : token.text || "";
      const lang = typeof token === "object" && token.lang ? token.lang.trim() : "";
      let inner = escapeHtml(code);
      let codeClass = "";
      if (window.hljs) {
        try {
          inner = lang && window.hljs.getLanguage(lang)
            ? window.hljs.highlight(code, { language: lang }).value
            : window.hljs.highlightAuto(code).value;
          codeClass = ' class="hljs"';
        } catch (_err) {
          inner = escapeHtml(code);
        }
      }
      const label = escapeHtml(lang || "text");
      return `
        <div class="code-block">
          <div class="code-block-header">
            <span class="code-lang">${label}</span>
            <button type="button" class="btn-copy-code" data-copy-code="true">Copy</button>
          </div>
          <pre><code${codeClass}>${inner}</code></pre>
        </div>
      `;
    };

    return window.marked.parse(raw, { renderer, gfm: true, breaks: true });
  }

  function isNearBottom() {
    const gap = els.timeline.scrollHeight - els.timeline.scrollTop - els.timeline.clientHeight;
    return gap < 110;
  }

  function updateScrollButton() {
    if (!els.btnScrollBottom) return;
    const show = !isNearBottom() && els.timeline.scrollHeight > els.timeline.clientHeight + 120;
    els.btnScrollBottom.classList.toggle("hidden", !show);
  }

  function scrollTimeline(force = false) {
    if (force || state.stickToBottom) {
      els.timeline.scrollTop = els.timeline.scrollHeight;
      state.stickToBottom = true;
    }
    updateScrollButton();
  }

  function clearTimelineEmpty() {
    const empty = els.timeline.querySelector(".timeline-empty");
    if (empty) empty.remove();
  }

  function updateSendState() {
    if (!els.btnSend) return;
    const empty = !els.promptInput || !els.promptInput.value.trim();
    els.btnSend.disabled = state.busy || empty;
  }

  function setTurnBusy(busy) {
    state.busy = busy;
    document.querySelectorAll(".history-resume").forEach((btn) => { btn.disabled = busy; });
    document.querySelectorAll(".history-link").forEach((btn) => { btn.disabled = busy; });
    if (els.btnNewSession) els.btnNewSession.disabled = busy;
    updateSendState();
    els.btnSend.classList.toggle("hidden", busy);
    if (els.btnStop) {
      els.btnStop.disabled = !busy;
      els.btnStop.classList.toggle("hidden", !busy);
    }
    if (!busy) hideThinking();
  }

  function showThinking(label) {
    hideThinking();
    clearTimelineEmpty();
    const row = document.createElement("div");
    row.className = "thinking-row";
    row.setAttribute("aria-live", "polite");
    row.innerHTML = `<span class="thinking-dots" aria-hidden="true"><span></span><span></span><span></span></span><span class="thinking-label"></span>`;
    row.querySelector(".thinking-label").textContent = label || "Rubik is thinking";
    els.timeline.appendChild(row);
    state.thinkingEl = row;
    scrollTimeline();
  }

  function hideThinking() {
    if (state.thinkingEl) {
      state.thinkingEl.remove();
      state.thinkingEl = null;
    }
  }

  function hideTranscriptLoading() {
    if (state.transcriptLoadingEl) {
      state.transcriptLoadingEl.remove();
      state.transcriptLoadingEl = null;
    }
  }

  function showTranscriptLoading() {
    hideTranscriptLoading();
    clearTimelineEmpty();
    const row = document.createElement("div");
    row.className = "thinking-row transcript-loading-row";
    row.setAttribute("aria-live", "polite");
    row.innerHTML = `<span class="thinking-dots" aria-hidden="true"><span></span><span></span><span></span></span><span class="thinking-label"></span>`;
    row.querySelector(".thinking-label").textContent = "Loading conversation…";
    els.timeline.appendChild(row);
    state.transcriptLoadingEl = row;
    scrollTimeline(true);
  }

  function addMessageActions(card, rawText) {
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

  function appendUserMessage(prompt, forceScroll = true) {
    clearTimelineEmpty();
    if (!state.hasCustomTitle) setConversationTitle(prompt);
    const card = document.createElement("article");
    card.className = "message message-user";
    card.innerHTML = `<div class="message-role">You</div><div class="message-body"></div>`;
    card.querySelector(".message-body").innerHTML = renderMarkdown(prompt);
    els.timeline.appendChild(card);
    addMessageActions(card, prompt);
    scrollTimeline(forceScroll);
  }

  function ensureAssistantMessage() {
    if (state.currentAssistantEl) return state.currentAssistantEl;
    hideThinking();
    clearTimelineEmpty();

    const card = document.createElement("article");
    card.className = "message message-assistant";
    card.innerHTML = `<div class="message-role">Rubik</div><div class="message-body"></div>`;
    els.timeline.appendChild(card);
    state.currentAssistantEl = card;
    state.currentAssistantText = "";
    return card;
  }

  function renderStreamingMessage() {
    const card = state.currentAssistantEl;
    if (!card || !card.isConnected) return;
    const body = card.querySelector(".message-body");
    if (!body) return;
    body.innerHTML = renderMarkdown(state.currentAssistantText);
    scrollTimeline();
  }

  function cancelScheduledStreamingRender() {
    if (state.streamRafId !== null) {
      if (typeof window.cancelAnimationFrame === "function") {
        window.cancelAnimationFrame(state.streamRafId);
      }
      state.streamRafId = null;
    }
  }

  function flushStreamingRender() {
    cancelScheduledStreamingRender();
    renderStreamingMessage();
  }

  function scheduleStreamingRender() {
    if (typeof window.requestAnimationFrame !== "function") {
      renderStreamingMessage();
      return;
    }
    if (state.streamRafId !== null) return;
    const rafId = window.requestAnimationFrame(() => {
      if (state.streamRafId === rafId) state.streamRafId = null;
      renderStreamingMessage();
    });
    state.streamRafId = rafId;
  }

  function appendNotice(text, kind) {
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

  function formatJson(value) {
    if (typeof value === "string") return value;
    try {
      return JSON.stringify(value, null, 2);
    } catch (_err) {
      return String(value);
    }
  }

  function extractToolPreview(args) {
    if (!args) return "";
    if (typeof args === "string") {
      try {
        return extractToolPreview(JSON.parse(args));
      } catch (_err) {
        return args.trim().split("\n")[0].slice(0, 72);
      }
    }
    if (typeof args === "object") {
      const keys = ["path", "file_path", "file", "query", "pattern", "command", "cmd", "url", "symbol", "name"];
      for (const key of keys) {
        if (args[key] !== undefined && args[key] !== null && String(args[key]).trim()) {
          return String(args[key]).trim().split("\n")[0].slice(0, 72);
        }
      }
    }
    return "";
  }

  function normalizeToolName(name) {
    return String(name || "")
      .replace(/([a-z0-9])([A-Z])/g, "$1_$2")
      .replace(/([A-Z]+)([A-Z][a-z])/g, "$1_$2")
      .replace(/-/g, "_")
      .toLowerCase();
  }

  const TOOL_VERBS = [
    [/(^|_)(read|view)(_|$)|(^|_)open_file(_|$)/, "Reading"],
    [/(^|_)write(_|$)|(^|_)create_file(_|$)/, "Creating"],
    [/(^|_)(edit|patch)(_|$)|(^|_)apply_patch(_|$)|(^|_)str_replace(_|$)/, "Editing"],
    [/(^|_)(grep|search|rg)(_|$)|(^|_)find_in(_|$)/, "Searching"],
    [/(^|_)(glob|ls)(_|$)|(^|_)find_files(_|$)|(^|_)list_files(_|$)/, "Finding files"],
    [/(^|_)(bash|exec|shell|terminal)(_|$)|(^|_)run_command(_|$)/, "Running"],
    [/(^|_)(web|fetch|http)(_|$)/, "Fetching"],
    [/(^|_)(subagent|delegate|spawn)(_|$)/, "Delegating"],
    [/(^|_)(test|lint)(_|$)/, "Checking"],
    [/(^|_)git(_|$)/, "Git"]
  ];

  function humanizeTool(name, args) {
    const normalized = normalizeToolName(name);
    const verbEntry = TOOL_VERBS.find(([pattern]) => pattern.test(normalized));
    let label = verbEntry ? verbEntry[1] : String(name || "tool").replace(/_/g, " ");
    if (!verbEntry) label = label.charAt(0).toUpperCase() + label.slice(1);
    let target = extractToolPreview(args);
    if (target && /(^|_)(read|edit|write|create|open|view)(_|$)/.test(normalized)) {
      target = target.split("/").pop() || target;
    }
    return { label, target };
  }

  const TOOL_STATUS_TITLES = {
    running: "Running",
    done: "Done",
    error: "Failed",
    muted: "Stopped"
  };

  function setToolStatus(card, kind) {
    const icon = card.querySelector(".tool-status-icon");
    if (!icon) return;
    icon.className = `tool-status-icon is-${kind}`;
    icon.innerHTML = kind === "done" ? CHECK_ICON : (kind === "error" ? X_ICON : "");
    icon.title = TOOL_STATUS_TITLES[kind] || "Failed";
  }

  function upsertToolCard(data, isResult) {
    flushStreamingRender();
    hideThinking();
    clearTimelineEmpty();
    const name = data.name || data.tool || "tool";
    const explicitKey = data.tool_call_id || data.id || null;
    let entry = explicitKey ? state.toolCards.get(explicitKey) : null;

    if (!entry && isResult) {
      entry = state.runningTools.find((item) => item.name === name && !item.done) || null;
    }

    if (!entry) {
      const wrapper = document.createElement("div");
      wrapper.className = "tool-card";
      wrapper.innerHTML = `
        <details class="tool-card-inner">
          <summary>
            ${CHEVRON_ICON}
            <span class="tool-label"></span>
            <span class="tool-target"></span>
            <span class="tool-status-icon is-running" title="Running"></span>
          </summary>
          <div class="tool-section tool-args-section">
            <div class="tool-section-label">Details</div>
            <pre class="tool-pre tool-args"></pre>
          </div>
          <div class="tool-section tool-output-section hidden">
            <div class="tool-section-label">Output</div>
            <pre class="tool-pre tool-output"></pre>
          </div>
        </details>
      `;
      els.timeline.appendChild(wrapper);
      entry = { name, el: wrapper, done: false };
      if (explicitKey) state.toolCards.set(explicitKey, entry);
      state.runningTools.push(entry);
    }

    const card = entry.el;
    const rawArgs = data.arguments !== undefined ? data.arguments : data.args;

    if (!isResult && rawArgs !== undefined) {
      const { label, target } = humanizeTool(name, rawArgs);
      card.querySelector(".tool-label").textContent = label;
      card.querySelector(".tool-target").textContent = target;
      card.querySelector(".tool-args").textContent = `${name}\n${formatJson(rawArgs)}`;
    } else if (!isResult) {
      card.querySelector(".tool-label").textContent = humanizeTool(name, null).label;
      card.querySelector(".tool-args").textContent = name;
    }

    if (isResult) {
      entry.done = true;
      const isError = Boolean(data.error || data.status === "error");
      setToolStatus(card, isError ? "error" : "done");

      const outputSection = card.querySelector(".tool-output-section");
      outputSection.classList.remove("hidden");
      const output = data.output !== undefined ? data.output : data.result;
      card.querySelector(".tool-output").textContent = formatJson(output ?? "");
    }

    scrollTimeline();
  }

  function finalizeRunningTools(finalStatus) {
    state.runningTools.forEach((entry) => {
      if (entry.done) return;
      entry.done = true;
      setToolStatus(entry.el, finalStatus === "done" ? "done" : "muted");
    });
    state.runningTools = [];
  }

  function renderApprovalCard(data) {
    const id = data.id;
    if (!id || state.approvalCards.has(id)) return;
    clearTimelineEmpty();

    const kind = data.kind || "approval";
    const isAskUser = kind === "ask_user";
    const options = Array.isArray(data.options) ? data.options : [];
    const details = data.details && Object.keys(data.details).length > 0 ? formatJson(data.details) : "";

    const card = document.createElement("article");
    card.className = "approval-card";
    card.dataset.approvalId = id;
    card.innerHTML = `
      <div class="approval-header">
        <span class="badge badge-accent approval-kind"></span>
        <span class="badge badge-muted approval-status">pending</span>
      </div>
      <div class="approval-title"></div>
      <details class="approval-details-wrap hidden">
        <summary>Details</summary>
        <pre class="tool-pre approval-details"></pre>
      </details>
      <div class="approval-options hidden"></div>
      <div class="approval-answer-row hidden">
        <input type="text" class="approval-input" placeholder="Type your answer..." aria-label="Type your answer" />
        <button type="button" class="btn btn-primary btn-sm approval-submit">Submit</button>
      </div>
      <div class="approval-actions"></div>
    `;

    card.querySelector(".approval-kind").textContent = isAskUser ? "Question" : (kind === "approval" ? "Permission" : kind);
    card.querySelector(".approval-title").textContent = data.title || (isAskUser ? "Rubik has a question for you" : "Rubik needs your permission");

    if (details) {
      const detailsEl = card.querySelector(".approval-details");
      detailsEl.textContent = details;
      card.querySelector(".approval-details-wrap").classList.remove("hidden");
    }

    const submitDecision = async (decision, answer) => {
      card.querySelectorAll("button, input").forEach((el) => { el.disabled = true; });
      const payload = answer !== undefined ? { decision, answer } : { decision };
      const res = await apiPost(
        `/sessions/${encodeURIComponent(sessionId)}/approvals/${encodeURIComponent(id)}`,
        payload
      );
      if (!res.ok) {
        appendNotice(res.data.error || `Approval failed (${res.status})`, "error");
        if (res.status !== 409) {
          card.querySelectorAll("button, input").forEach((el) => { el.disabled = false; });
        }
      }
    };

    if (options.length > 0) {
      const optionsEl = card.querySelector(".approval-options");
      optionsEl.classList.remove("hidden");
      options.forEach((opt) => {
        const btn = document.createElement("button");
        btn.type = "button";
        btn.className = "btn btn-sm";
        btn.textContent = opt;
        btn.addEventListener("click", () => submitDecision("answer", opt));
        optionsEl.appendChild(btn);
      });
    }

    const actionsEl = card.querySelector(".approval-actions");
    if (isAskUser) {
      const answerRow = card.querySelector(".approval-answer-row");
      answerRow.classList.remove("hidden");
      const inputEl = card.querySelector(".approval-input");
      const submitBtn = card.querySelector(".approval-submit");
      submitBtn.addEventListener("click", () => submitDecision("answer", inputEl.value));
      inputEl.addEventListener("keydown", (ev) => {
        if (ev.key === "Enter") {
          ev.preventDefault();
          submitDecision("answer", inputEl.value);
        }
      });

      const denyBtn = document.createElement("button");
      denyBtn.type = "button";
      denyBtn.className = "btn btn-danger btn-sm";
      denyBtn.textContent = "Cancel";
      denyBtn.addEventListener("click", () => submitDecision("deny"));
      actionsEl.appendChild(denyBtn);
    } else {
      const approveBtn = document.createElement("button");
      approveBtn.type = "button";
      approveBtn.className = "btn btn-success btn-sm";
      approveBtn.textContent = "Approve";
      approveBtn.addEventListener("click", () => submitDecision("approve"));

      const denyBtn = document.createElement("button");
      denyBtn.type = "button";
      denyBtn.className = "btn btn-danger btn-sm";
      denyBtn.textContent = "Deny";
      denyBtn.addEventListener("click", () => submitDecision("deny"));

      actionsEl.appendChild(approveBtn);
      actionsEl.appendChild(denyBtn);
    }

    els.timeline.appendChild(card);
    state.approvalCards.set(id, card);
    scrollTimeline(true);

    if (!isPaletteOpen()) {
      const active = document.activeElement;
      if (!active || active === document.body || active === els.promptInput) {
        const focusTarget = isAskUser
          ? card.querySelector(".approval-input")
          : card.querySelector(".approval-actions .btn");
        if (focusTarget) focusTarget.focus();
      }
    }
  }

  function resolveApprovalCard(data) {
    const card = state.approvalCards.get(data.id);
    if (!card) return;

    card.classList.add("approval-resolved");
    card.querySelectorAll("button, input").forEach((el) => { el.disabled = true; });

    const statusBadge = card.querySelector(".approval-status");
    const decision = data.decision || "resolved";
    const label = data.answer ? `${decision}: ${data.answer}` : decision;
    statusBadge.textContent = label;
    const isPositive = decision === "approve" || decision === "answer";
    statusBadge.className = `badge ${isPositive ? "badge-success" : "badge-error"} approval-status`;
  }

  async function apiPost(path, body) {
    try {
      const res = await fetch(path, {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          "X-CSRF-Token": csrfToken
        },
        body: JSON.stringify(body || {})
      });
      const data = await res.json().catch(() => ({}));
      return { ok: res.ok, status: res.status, data };
    } catch (_err) {
      return { ok: false, status: 0, data: { error: "Network error — server unreachable." } };
    }
  }

  async function apiDelete(path) {
    try {
      const res = await fetch(path, {
        method: "DELETE",
        headers: { "X-CSRF-Token": csrfToken }
      });
      const data = await res.json().catch(() => ({}));
      return { ok: res.ok, status: res.status, data };
    } catch (_err) {
      return { ok: false, status: 0, data: { error: "Network error — server unreachable." } };
    }
  }

  function scrollToDiffFile(relPath) {
    const headers = els.diffViewer.querySelectorAll(".d2h-file-name");
    for (const header of headers) {
      const text = (header.textContent || "").trim();
      if (text === relPath || text.endsWith(`/${relPath}`) || text.includes(relPath)) {
        const wrapper = header.closest(".d2h-file-wrapper") || header;
        wrapper.scrollIntoView({ behavior: prefersReducedMotion() ? "auto" : "smooth", block: "start" });
        return;
      }
    }
  }

  function setDiffPaneOpen(open) {
    appEl.classList.toggle("diff-collapsed", !open);
    if (els.btnToggleDiff) {
      els.btnToggleDiff.setAttribute("aria-expanded", String(Boolean(open)));
    }
  }

  function renderDirtyFiles(files, stats) {
    const prevCount = state.dirtyFiles.length;
    state.dirtyFiles = Array.isArray(files) ? files : [];
    const count = state.dirtyFiles.length;
    const hasDirty = count > 0;

    if (prevCount === 0 && count > 0 && state.diffAutoOpenPending) {
      state.diffAutoOpenPending = false;
      setDiffPaneOpen(true);
    }
    if (count === 0 && !state.busy) state.diffAutoOpenPending = false;
    if (!hasDirty) resetNewSessionConfirm();

    if (els.stagedGroup) els.stagedGroup.classList.toggle("hidden", !hasDirty);
    if (els.diffStats) {
      if (hasDirty && stats && (stats.additions > 0 || stats.deletions > 0)) {
        const fileLabel = count === 1 ? "1 file" : `${count} files`;
        els.diffStats.innerHTML = `<span class="stat-add">+${Number(stats.additions) || 0}</span> <span class="stat-del">−${Number(stats.deletions) || 0}</span> · ${fileLabel} · not saved yet`;
      } else if (hasDirty) {
        els.diffStats.textContent = "Not saved yet — review before applying";
      } else {
        els.diffStats.textContent = "Nothing is saved yet — review before applying";
      }
    }
    if (els.btnDiscardAll) {
      if (els.btnDiscardAll._confirmTimer) {
        clearTimeout(els.btnDiscardAll._confirmTimer);
        els.btnDiscardAll._confirmTimer = null;
      }
      els.btnDiscardAll.textContent = "Discard all";
      els.btnDiscardAll.classList.remove("confirming");
      delete els.btnDiscardAll.dataset.confirming;
    }

    els.dirtyCount.textContent = String(count);
    els.dirtyCount.classList.toggle("has-items", hasDirty);
    if (els.diffFileCount) {
      els.diffFileCount.textContent = String(count);
      els.diffFileCount.classList.toggle("has-items", hasDirty);
    }
    if (els.diffToggleCount) {
      els.diffToggleCount.textContent = String(count);
      els.diffToggleCount.classList.toggle("hidden", !hasDirty);
    }
    if (els.btnToggleDiff) {
      els.btnToggleDiff.classList.toggle("has-changes", hasDirty);
    }

    els.btnApplyAll.disabled = !hasDirty;
    els.btnDiscardAll.disabled = !hasDirty;

    els.dirtyList.innerHTML = "";
    if (!hasDirty) {
      const li = document.createElement("li");
      li.className = "list-empty";
      li.textContent = "Clean working buffer";
      els.dirtyList.appendChild(li);
    } else {
      state.dirtyFiles.forEach((relPath) => {
        const li = document.createElement("li");
        li.className = "file-item";
        const btn = document.createElement("button");
        btn.type = "button";
        btn.className = "file-item-btn";
        btn.title = relPath;
        btn.setAttribute("aria-label", relPath);
        btn.innerHTML = `<span class="file-name"></span><span class="badge badge-dirty">M</span>`;
        btn.querySelector(".file-name").textContent = relPath;
        btn.addEventListener("click", () => {
          setDiffPaneOpen(true);
          scrollToDiffFile(relPath);
        });
        li.appendChild(btn);
        els.dirtyList.appendChild(li);
      });
    }

    if (els.diffFilesStrip) {
      els.diffFilesStrip.innerHTML = "";
      els.diffFilesStrip.classList.toggle("hidden", !hasDirty);
      state.dirtyFiles.forEach((relPath) => {
        const row = document.createElement("div");
        row.className = "diff-file-row";
        row.innerHTML = `
          <button type="button" class="diff-file-jump" title="${escapeHtml(relPath)}">
            <span class="badge badge-dirty">M</span>
            <span class="file-name">${escapeHtml(relPath)}</span>
          </button>
          <div class="diff-file-row-actions">
            <button type="button" class="btn btn-ghost-danger btn-xs diff-file-discard">Discard</button>
            <button type="button" class="btn btn-ghost btn-xs diff-file-apply">Apply</button>
          </div>
        `;
        row.querySelector(".diff-file-apply").setAttribute("aria-label", `Apply changes in ${relPath}`);
        row.querySelector(".diff-file-discard").setAttribute("aria-label", `Discard changes in ${relPath}`);
        row.querySelector(".diff-file-jump").addEventListener("click", () => scrollToDiffFile(relPath));
        row.querySelector(".diff-file-apply").addEventListener("click", () => applyBuffer(false, [relPath]));
        row.querySelector(".diff-file-discard").addEventListener("click", () => discardBuffer([relPath]));
        els.diffFilesStrip.appendChild(row);
      });
    }
  }

  function renderDiff(diffText) {
    const nextDiff = diffText || "";
    if (nextDiff === state.lastDiff && state.diffFormat === state.lastDiffFormat) return;
    state.lastDiff = nextDiff;
    state.lastDiffFormat = state.diffFormat;
    if (!state.lastDiff.trim()) {
      els.diffViewer.innerHTML = `
        <div class="diff-empty">
          <div class="diff-empty-icon" aria-hidden="true">
            <svg width="22" height="22" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"><path d="M12 3v18"/><path d="m8 7-4 5 4 5"/><path d="m16 7 4 5-4 5"/></svg>
          </div>
          <div class="diff-empty-title">No changes yet</div>
          <div class="diff-empty-sub">When Rubik edits a file, you'll review it here before anything is saved to disk.</div>
        </div>
      `;
      return;
    }

    if (window.Diff2Html && typeof window.Diff2Html.html === "function") {
      els.diffViewer.innerHTML = window.Diff2Html.html(state.lastDiff, {
        drawFileList: false,
        matching: "lines",
        outputFormat: state.diffFormat
      });
    } else {
      els.diffViewer.innerHTML = `<pre class="tool-pre">${escapeHtml(state.lastDiff)}</pre>`;
    }
  }

  async function refreshBuffer() {
    try {
      const headers = {};
      if (state.bufferEtag) headers["If-None-Match"] = state.bufferEtag;
      const res = await fetch(`/sessions/${encodeURIComponent(sessionId)}/buffer`, { headers });
      if (res.status === 304) return;
      if (!res.ok) return;
      const data = await res.json();
      renderDirtyFiles(data.dirty_files, data.stats);
      renderDiff(data.diff);
      const etag = res.headers.get("ETag");
      if (etag) state.bufferEtag = etag;
    } catch (_err) {
      // Ignore transient network errors during background refresh.
    }
  }

  function showConflicts(conflicts) {
    els.conflictList.innerHTML = "";
    conflicts.forEach((item) => {
      const li = document.createElement("li");
      li.textContent = `${item.path} (${item.reason || "conflict"})`;
      els.conflictList.appendChild(li);
    });
    els.conflictBanner.classList.remove("hidden");
  }

  function hideConflicts() {
    els.conflictBanner.classList.add("hidden");
    els.conflictList.innerHTML = "";
  }

  async function applyBuffer(force, paths = null) {
    hideConflicts();
    const payload = { force: Boolean(force) };
    if (Array.isArray(paths)) payload.paths = paths;
    const res = await apiPost(`/sessions/${encodeURIComponent(sessionId)}/buffer/apply`, payload);
    if (res.status === 409 && Array.isArray(res.data.conflicts) && res.data.conflicts.length > 0) {
      showConflicts(res.data.conflicts);
    } else if (!res.ok) {
      showToast(res.data.error || "Failed to apply changes", "error");
    } else {
      const n = Array.isArray(res.data.applied) ? res.data.applied.length : 0;
      showToast(n === 1 ? "Saved 1 file" : `Saved ${n} files`, "success");
    }
    await refreshBuffer();
  }

  async function discardBuffer(paths = null) {
    hideConflicts();
    const payload = Array.isArray(paths) ? { paths } : {};
    const res = await apiPost(`/sessions/${encodeURIComponent(sessionId)}/buffer/discard`, payload);
    if (!res.ok) {
      showToast(res.data.error || "Failed to discard changes", "error");
    } else {
      const n = Array.isArray(res.data.discarded) ? res.data.discarded.length : 0;
      showToast(n === 1 ? "Discarded 1 change" : `Discarded ${n} changes`, "warning");
    }
    await refreshBuffer();
  }

  function disconnectEvents() {
    if (state.eventSource) {
      state.eventSource.close();
      state.eventSource = null;
    }
  }

  function connectEvents() {
    disconnectEvents();
    const source = new EventSource(`/sessions/${encodeURIComponent(sessionId)}/events`);
    state.eventSource = source;

    source.onopen = () => {
      els.sseStatus.textContent = "Connected";
      els.sseStatus.className = "connection-badge status-connected";
      if (state.sseDisconnected) {
        state.sseDisconnected = false;
        showToast("Reconnected", "success");
      }
    };

    source.onerror = () => {
      const closed = source.readyState === EventSource.CLOSED;
      els.sseStatus.textContent = closed ? "Disconnected" : "Reconnecting";
      els.sseStatus.className = `connection-badge ${closed ? "status-error" : "status-connecting"}`;
      if (!state.sseDisconnected) {
        state.sseDisconnected = true;
        showToast(closed ? "Connection lost" : "Connection lost — reconnecting…", "error");
      }
    };

    const parseData = (ev) => {
      try {
        return JSON.parse(ev.data);
      } catch (_err) {
        return { text: ev.data };
      }
    };

    source.addEventListener("turn_started", () => {
      flushStreamingRender();
      state.diffAutoOpenPending = true;
      setTurnBusy(true);
      state.currentAssistantEl = null;
      state.currentAssistantText = "";
      showThinking(state.planOnly ? "Planning your request" : "Rubik is thinking");
    });

    source.addEventListener("chunk", (ev) => {
      const data = parseData(ev);
      const text = data.text || data.content || data.delta || "";
      if (!text) return;
      ensureAssistantMessage();
      state.currentAssistantText += text;
      scheduleStreamingRender();
    });

    source.addEventListener("chunk_end", () => {
      flushStreamingRender();
      if (state.currentAssistantEl) {
        addMessageActions(state.currentAssistantEl, state.currentAssistantText);
      }
      state.currentAssistantEl = null;
      state.currentAssistantText = "";
    });

    source.addEventListener("tool_call", (ev) => {
      upsertToolCard(parseData(ev), false);
    });

    source.addEventListener("tool_result", (ev) => {
      upsertToolCard(parseData(ev), true);
    });

    source.addEventListener("llm_retry", (ev) => {
      const data = parseData(ev);
      const attempt = data.attempt ? ` (attempt ${data.attempt})` : "";
      appendNotice(`LLM retry${attempt}: ${data.reason || data.error || "retrying request"}`, "warning");
    });

    source.addEventListener("turn_completed", () => {
      flushStreamingRender();
      if (state.currentAssistantEl) {
        addMessageActions(state.currentAssistantEl, state.currentAssistantText);
      }
      state.currentAssistantEl = null;
      state.currentAssistantText = "";
      finalizeRunningTools("done");
      setTurnBusy(false);
      refreshBuffer();
      refreshHistory();
    });

    source.addEventListener("turn_cancelled", () => {
      flushStreamingRender();
      state.currentAssistantEl = null;
      state.currentAssistantText = "";
      finalizeRunningTools("cancelled");
      setTurnBusy(false);
      appendNotice("Turn cancelled.", "warning");
      refreshBuffer();
    });

    source.addEventListener("turn_error", (ev) => {
      const data = parseData(ev);
      flushStreamingRender();
      state.currentAssistantEl = null;
      state.currentAssistantText = "";
      finalizeRunningTools("error");
      setTurnBusy(false);
      appendNotice(data.message || data.error || "Turn failed.", "error");
    });

    source.addEventListener("buffer_updated", () => {
      refreshBuffer();
    });

    source.addEventListener("approval_requested", (ev) => {
      renderApprovalCard(parseData(ev));
    });

    source.addEventListener("approval_resolved", (ev) => {
      resolveApprovalCard(parseData(ev));
    });

    const handleSubagentEvent = (eventName) => (ev) => {
      const data = parseData(ev);
      const id = data.subagent_id || data.unit_id || data.agent_id || data.id || data.name || null;
      const status = data.state || data.status || eventName;
      const summary = data.message || data.summary || data.error || data.reason || data.output || data.text || "";
      state.subagents.push({
        id: id ? String(id) : null,
        event: eventName,
        status: String(status),
        summary: String(summary).split("\n")[0].slice(0, 300),
        payload: data
      });
      if (state.subagents.length > 100) {
        state.subagents.splice(0, state.subagents.length - 100);
      }
      renderSubagents();
    };

    source.addEventListener("subagent_completed", handleSubagentEvent("subagent_completed"));
    source.addEventListener("subagent_error_paused", handleSubagentEvent("subagent_error_paused"));
    source.addEventListener("subagent_message_to_parent", handleSubagentEvent("subagent_message_to_parent"));
    source.addEventListener("unit_state_changed", handleSubagentEvent("unit_state_changed"));
  }

  function readStoredTheme() {
    try {
      const stored = window.localStorage.getItem(THEME_STORAGE_KEY);
      return stored === "light" ? "light" : "dark";
    } catch (_err) {
      return "dark";
    }
  }

  function applyTheme(theme) {
    const normalized = theme === "light" ? "light" : "dark";
    document.documentElement.setAttribute("data-theme", normalized);
    if (els.btnThemeToggle) {
      els.btnThemeToggle.innerHTML = normalized === "light" ? THEME_ICON_MOON : THEME_ICON_SUN;
      els.btnThemeToggle.setAttribute("aria-pressed", String(normalized === "light"));
    }
  }

  function toggleTheme() {
    const current = document.documentElement.getAttribute("data-theme") === "light" ? "light" : "dark";
    const next = current === "light" ? "dark" : "light";
    applyTheme(next);
    try {
      window.localStorage.setItem(THEME_STORAGE_KEY, next);
    } catch (_err) {
      // Ignore storage errors in restricted browsing contexts.
    }
  }

  async function refreshModels() {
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

  function buildEmptyTranscriptHero(keepTitle = false) {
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

  function restoreEmptyHeroIfTimelineEmpty() {
    if (!els.timeline || els.timeline.children.length > 0) return;
    els.timeline.appendChild(buildEmptyTranscriptHero(true));
  }

  function renderTranscriptMessages(messages) {
    cancelScheduledStreamingRender();
    hideTranscriptLoading();
    state.currentAssistantEl = null;
    state.currentAssistantText = "";
    state.toolCards.clear();
    state.runningTools = [];
    state.approvalCards.clear();
    els.timeline.innerHTML = "";

    const displayable = messages.filter((m) => (m.role === "user" || m.role === "assistant") && (m.content || "").trim());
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
      }
    });
    scrollTimeline(true);
  }

  async function hydrateActiveSession() {
    try {
      const [statusRes, transcriptRes, approvalsRes] = await Promise.all([
        fetch(`/sessions/${encodeURIComponent(sessionId)}/status`),
        fetch(`/sessions/${encodeURIComponent(sessionId)}/transcript`),
        fetch(`/sessions/${encodeURIComponent(sessionId)}/approvals`)
      ]);

      if (statusRes.ok) {
        const statusData = await statusRes.json();
        if (statusData.turn_active) setTurnBusy(true);
      }

      if (transcriptRes.ok) {
        const tData = await transcriptRes.json();
        const msgs = Array.isArray(tData.messages) ? tData.messages : [];
        if (msgs.some((m) => (m.role === "user" || m.role === "assistant") && (m.content || "").trim())) {
          renderTranscriptMessages(msgs);
        }
      }

      if (approvalsRes.ok) {
        const aData = await approvalsRes.json();
        const pending = Array.isArray(aData.approvals) ? aData.approvals : [];
        pending.forEach((item) => renderApprovalCard(item));
      }
    } catch (_err) {
      // Non-fatal on initial boot.
    }
  }

  async function viewTranscript(targetSessionId) {
    if (state.busy) {
      showToast("Wait for the current reply to finish first", "warning");
      return;
    }
    const requestId = ++state.transcriptRequestId;
    showTranscriptLoading();
    closeMobileSidebar();
    try {
      const res = await fetch(`/sessions/${encodeURIComponent(targetSessionId)}/transcript`);
      if (requestId !== state.transcriptRequestId) return;
      if (!res.ok) {
        hideTranscriptLoading();
        restoreEmptyHeroIfTimelineEmpty();
        showToast(`Failed to load transcript for ${targetSessionId}`, "error");
        return;
      }
      const data = await res.json();
      if (requestId !== state.transcriptRequestId) return;
      hideTranscriptLoading();
      state.hasCustomTitle = false;
      state.viewingSessionId = targetSessionId;
      renderTranscriptMessages(Array.isArray(data.messages) ? data.messages : []);
      renderHistoryList();
      if (targetSessionId !== sessionId) {
        appendNotice(`Previewing read-only transcript (${targetSessionId}). Click Resume in the sidebar to continue it.`, "warning");
      }
      closeMobileSidebar();
    } catch (_err) {
      if (requestId !== state.transcriptRequestId) return;
      hideTranscriptLoading();
      restoreEmptyHeroIfTimelineEmpty();
      showToast("Network error loading transcript", "error");
    }
  }

  async function resumeSession(sourceSessionId) {
    const res = await apiPost(`/sessions/${encodeURIComponent(sourceSessionId)}/resume`, {
      activate: true
    });
    if (!res.ok) {
      showToast(res.data.error || `Failed to resume session`, "error");
      return;
    }
    if (res.data.activated) {
      window.location.reload();
      return;
    }
    state.resumedFrom = sourceSessionId;
    state.viewingSessionId = sourceSessionId;
    state.hasCustomTitle = false;
    renderTranscriptMessages(Array.isArray(res.data.messages) ? res.data.messages : []);
    refreshHistory();
    showToast(`Resumed conversation (${res.data.message_count} messages)`, "success");
  }

  function resetNewSessionConfirm() {
    const btn = els.btnNewSession;
    if (!btn) return;
    if (btn._confirmTimer) {
      clearTimeout(btn._confirmTimer);
      btn._confirmTimer = null;
    }
    delete btn.dataset.confirming;
    btn.classList.remove("confirming");
    const label = btn.querySelector("span");
    if (label) label.textContent = "New conversation";
  }

  async function createNewSession() {
    if (state.busy) return;
    if (state.dirtyFiles.length > 0 && els.btnNewSession && !els.btnNewSession.dataset.confirming) {
      const btn = els.btnNewSession;
      btn.dataset.confirming = "true";
      btn.classList.add("confirming");
      const label = btn.querySelector("span");
      if (label) label.textContent = "Discard changes & start new?";
      if (btn._confirmTimer) clearTimeout(btn._confirmTimer);
      btn._confirmTimer = window.setTimeout(resetNewSessionConfirm, 3000);
      return;
    }
    resetNewSessionConfirm();
    if (els.btnNewSession) els.btnNewSession.disabled = true;
    const res = await apiPost("/sessions", {});
    if (!res.ok) {
      if (els.btnNewSession) els.btnNewSession.disabled = false;
      showToast(res.data.error || "Could not start new conversation", "error");
      return;
    }
    window.location.reload();
  }

  function relativeTime(isoValue) {
    if (!isoValue) return "";
    const then = new Date(isoValue).getTime();
    if (Number.isNaN(then)) return "";
    const diffSec = Math.max(0, Math.floor((Date.now() - then) / 1000));
    if (diffSec < 60) return "Just now";
    if (diffSec < 3600) return `${Math.floor(diffSec / 60)}m ago`;
    if (diffSec < 86400) return `${Math.floor(diffSec / 3600)}h ago`;
    const days = Math.floor(diffSec / 86400);
    if (days === 1) return "Yesterday";
    if (days < 7) return `${days}d ago`;
    return new Date(then).toLocaleDateString(undefined, { month: "short", day: "numeric" });
  }

  function historyGroupLabel(isoValue) {
    if (!isoValue) return "Older";
    const then = new Date(isoValue);
    if (Number.isNaN(then.getTime())) return "Older";
    const now = new Date();
    const startOfDay = (d) => new Date(d.getFullYear(), d.getMonth(), d.getDate()).getTime();
    const diffDays = Math.floor((startOfDay(now) - startOfDay(then)) / 86400000);
    if (diffDays <= 0) return "Today";
    if (diffDays === 1) return "Yesterday";
    if (diffDays <= 7) return "Previous 7 days";
    return "Older";
  }

  function historyEntryLabel(entry) {
    const rawLabel = (entry.last_prompt || "").trim();
    return !rawLabel || rawLabel === "No prompt" ? "New conversation" : rawLabel;
  }

  async function deleteHistorySession(entryId, btn) {
    if (btn.disabled) return;
    if (btn.dataset.confirming) {
      if (btn._confirmTimer) {
        clearTimeout(btn._confirmTimer);
        btn._confirmTimer = null;
      }
      delete btn.dataset.confirming;
      btn.classList.remove("confirming");
      btn.title = "Delete conversation";
      btn.disabled = true;
      const res = await apiDelete(`/sessions/${encodeURIComponent(entryId)}`);
      if (!res.ok) {
        btn.disabled = false;
        showToast(res.data.error || "Could not delete conversation", "error");
        return;
      }
      showToast("Conversation deleted", "info");
      if (entryId === sessionId || entryId === state.viewingSessionId) {
        window.location.reload();
        return;
      }
      refreshHistory();
      return;
    }
    if (btn._confirmTimer) {
      clearTimeout(btn._confirmTimer);
      btn._confirmTimer = null;
    }
    btn.dataset.confirming = "true";
    btn.classList.add("confirming");
    btn.title = "Click again to delete";
    btn._confirmTimer = window.setTimeout(() => {
      btn._confirmTimer = null;
      delete btn.dataset.confirming;
      btn.classList.remove("confirming");
      btn.title = "Delete conversation";
    }, 3000);
  }

  function renderHistoryList() {
    if (!els.historyList) return;
    const query = state.historyQuery.trim().toLowerCase();
    const sessions = state.allSessions.filter((entry) => {
      if (!query) return true;
      return historyEntryLabel(entry).toLowerCase().includes(query);
    });

    els.historyList.innerHTML = "";
    if (sessions.length === 0) {
      const li = document.createElement("li");
      li.className = "list-empty";
      li.textContent = query ? "No matching conversations" : "No past conversations";
      els.historyList.appendChild(li);
      return;
    }

    let currentGroup = null;
    sessions.forEach((entry) => {
      const stamp = entry.mtime || entry.created_at || "";
      const group = historyGroupLabel(stamp);
      if (group !== currentGroup) {
        currentGroup = group;
        const labelLi = document.createElement("li");
        labelLi.className = "history-group-label";
        labelLi.textContent = group;
        els.historyList.appendChild(labelLi);
      }

      const li = document.createElement("li");
      const isViewing = entry.id === (state.viewingSessionId || sessionId);
      const isPageSession = entry.id === sessionId;
      li.className = `history-item${isViewing ? " is-active" : ""}`;
      const label = historyEntryLabel(entry);
      const meta = relativeTime(stamp);
      li.innerHTML = `
        <button type="button" class="history-link" title="${escapeHtml(label)}">
          <span class="history-preview">${escapeHtml(label)}</span>
          ${meta ? `<span class="history-meta">${escapeHtml(meta)}</span>` : ""}
        </button>
        <span class="history-item-actions">
          ${isPageSession ? '<span class="active-dot" title="Active session"></span>' : '<button type="button" class="btn btn-ghost btn-xs history-resume" title="Resume this conversation">Resume</button>'}
          <button type="button" class="btn-icon btn-icon-xs history-delete" title="Delete conversation" aria-label="Delete conversation">${TRASH_ICON}</button>
        </span>
      `;
      const linkBtn = li.querySelector(".history-link");
      linkBtn.disabled = state.busy === true;
      linkBtn.addEventListener("click", () => viewTranscript(entry.id));
      const resumeBtn = li.querySelector(".history-resume");
      if (resumeBtn) resumeBtn.setAttribute("aria-label", `Resume conversation: ${label}`);
      if (resumeBtn) {
        resumeBtn.disabled = state.busy === true;
        resumeBtn.addEventListener("click", (ev) => {
          ev.stopPropagation();
          resumeSession(entry.id);
        });
      }
      const deleteBtn = li.querySelector(".history-delete");
      if (deleteBtn) deleteBtn.setAttribute("aria-label", `Delete conversation: ${label}`);
      if (deleteBtn) {
        deleteBtn.addEventListener("click", (ev) => {
          ev.stopPropagation();
          deleteHistorySession(entry.id, deleteBtn);
        });
      }
      els.historyList.appendChild(li);
    });
  }

  async function refreshHistory() {
    if (!els.historyList) return;
    try {
      const res = await fetch("/sessions");
      if (!res.ok) return;
      const data = await res.json();
      state.allSessions = Array.isArray(data.sessions) ? data.sessions : [];
      renderHistoryList();
    } catch (_err) {
      // Ignore transient network errors.
    }
  }

  function renderSubagents() {
    if (!els.subagentList || !els.subagentCount) return;
    const entries = Array.isArray(state.subagents) ? state.subagents : [];
    els.subagentCount.textContent = String(entries.length);
    if (els.subagentsGroup) {
      els.subagentsGroup.classList.toggle("is-empty", entries.length === 0);
    }
    els.subagentList.innerHTML = "";

    if (entries.length === 0) {
      const li = document.createElement("li");
      li.className = "list-empty";
      li.textContent = "No active subagents";
      els.subagentList.appendChild(li);
      return;
    }

    entries.slice().reverse().forEach((entry) => {
      const li = document.createElement("li");
      li.className = "subagent-item";

      const header = document.createElement("div");
      header.className = "subagent-header";

      const idEl = document.createElement("span");
      idEl.className = "subagent-id";
      idEl.textContent = entry.id || entry.event || "subagent";

      const statusEl = document.createElement("span");
      const statusText = String(entry.status || entry.event || "info");
      const isError = /error|fail|paused/i.test(statusText) || entry.event === "subagent_error_paused";
      const isDone = /complete|done/i.test(statusText) || entry.event === "subagent_completed";
      statusEl.className = `badge ${isError ? "badge-error" : (isDone ? "badge-success" : "badge-accent")}`;
      statusEl.textContent = statusText;

      header.appendChild(idEl);
      header.appendChild(statusEl);
      li.appendChild(header);

      if (entry.summary) {
        const summaryEl = document.createElement("div");
        summaryEl.className = "subagent-summary";
        summaryEl.textContent = entry.summary;
        li.appendChild(summaryEl);
      }

      els.subagentList.appendChild(li);
    });
  }

  async function refreshSubagents() {
    if (!els.subagentList) return;
    try {
      const res = await fetch(`/sessions/${encodeURIComponent(sessionId)}/subagents`);
      if (!res.ok) return;
      const data = await res.json();
      state.subagents = Array.isArray(data.subagents) ? data.subagents : [];
      renderSubagents();
    } catch (_err) {
      // Ignore transient network errors.
    }
  }

  function closeMobileSidebar() {
    appEl.classList.remove("sidebar-open");
    if (els.btnMenu) els.btnMenu.setAttribute("aria-expanded", "false");
  }

  function toggleSidebar() {
    if (window.innerWidth <= 1024) {
      const open = appEl.classList.toggle("sidebar-open");
      if (els.btnMenu) els.btnMenu.setAttribute("aria-expanded", String(open));
      if (open && els.btnNewSession) els.btnNewSession.focus();
    } else {
      const collapsed = appEl.classList.toggle("sidebar-collapsed");
      if (els.btnMenu) els.btnMenu.setAttribute("aria-expanded", String(!collapsed));
      try {
        window.localStorage.setItem(SIDEBAR_STORAGE_KEY, collapsed ? "1" : "0");
      } catch (_err) {
        // Ignore storage errors in restricted browsing contexts.
      }
    }
  }

  function restoreSidebarPreference() {
    try {
      if (window.localStorage.getItem(SIDEBAR_STORAGE_KEY) === "1" && window.innerWidth > 1024) {
        appEl.classList.add("sidebar-collapsed");
        if (els.btnMenu) els.btnMenu.setAttribute("aria-expanded", "false");
      }
    } catch (_err) {
      // Ignore storage errors in restricted browsing contexts.
    }
  }

  function paletteActions() {
    return [
      { label: "New conversation", hint: "Start fresh", run: () => createNewSession() },
      { label: "Toggle changes panel", hint: "Review edits", run: () => setDiffPaneOpen(appEl.classList.contains("diff-collapsed")) },
      { label: "Toggle theme", hint: "Light / dark", run: () => toggleTheme() },
      { label: "Toggle sidebar", hint: "Show / hide", run: () => toggleSidebar() },
      { label: "Focus composer", hint: "Write a message", run: () => { els.promptInput.focus(); } },
      { label: "Search conversations", hint: "Filter history", run: () => { if (window.innerWidth <= 1024) { appEl.classList.add("sidebar-open"); if (els.btnMenu) els.btnMenu.setAttribute("aria-expanded", "true"); } if (els.historySearch) els.historySearch.focus(); } },
      { label: "Refresh conversations", hint: "Reload list", run: () => refreshHistory() },
      { label: "Refresh changes", hint: "Reload diffs", run: () => refreshBuffer() }
    ];
  }

  function isPaletteOpen() {
    return els.palette && !els.palette.classList.contains("hidden");
  }

  function renderPalette() {
    if (!els.paletteList || !els.paletteInput) return;
    const query = els.paletteInput.value.trim().toLowerCase();
    const all = paletteActions();
    state.paletteItems = query ? all.filter((item) => item.label.toLowerCase().includes(query)) : all;
    state.paletteIndex = Math.min(state.paletteIndex, Math.max(0, state.paletteItems.length - 1));
    els.paletteList.innerHTML = "";
    if (state.paletteItems.length === 0) {
      const li = document.createElement("li");
      li.className = "palette-empty";
      li.textContent = "No actions match your search";
      els.paletteList.appendChild(li);
      return;
    }
    state.paletteItems.forEach((item, idx) => {
      const li = document.createElement("li");
      const btn = document.createElement("button");
      btn.type = "button";
      btn.className = `palette-item${idx === state.paletteIndex ? " is-active" : ""}`;
      btn.innerHTML = `<span></span><span class="palette-item-hint"></span>`;
      btn.children[0].textContent = item.label;
      btn.children[1].textContent = item.hint;
      btn.addEventListener("click", () => runPaletteItem(idx));
      btn.addEventListener("mouseenter", () => {
        state.paletteIndex = idx;
        renderPaletteActive();
      });
      li.appendChild(btn);
      els.paletteList.appendChild(li);
    });
  }

  function renderPaletteActive() {
    if (!els.paletteList) return;
    els.paletteList.querySelectorAll(".palette-item").forEach((el, idx) => {
      el.classList.toggle("is-active", idx === state.paletteIndex);
    });
  }

  function runPaletteItem(idx) {
    const item = state.paletteItems[idx];
    closePalette();
    if (item) item.run();
  }

  function openPalette() {
    if (!els.palette || !els.paletteInput) return;
    if (!isPaletteOpen()) state.paletteReturnFocus = document.activeElement;
    els.palette.classList.remove("hidden");
    els.paletteInput.value = "";
    state.paletteIndex = 0;
    renderPalette();
    els.paletteInput.focus();
  }

  function closePalette() {
    if (els.palette) els.palette.classList.add("hidden");
    const returnFocus = state.paletteReturnFocus;
    state.paletteReturnFocus = null;
    if (returnFocus && document.contains(returnFocus) && typeof returnFocus.focus === "function") {
      returnFocus.focus();
    }
  }

  function setGreeting() {
    if (!els.emptyGreeting) return;
    const hour = new Date().getHours();
    if (hour < 12) els.emptyGreeting.textContent = "Good morning";
    else if (hour < 18) els.emptyGreeting.textContent = "Good afternoon";
    else els.emptyGreeting.textContent = "Good evening";
  }

  /* Event Bindings */
  if (els.btnMenu) els.btnMenu.addEventListener("click", toggleSidebar);
  if (els.btnCollapseSidebar) els.btnCollapseSidebar.addEventListener("click", toggleSidebar);
  if (els.sidebarBackdrop) els.sidebarBackdrop.addEventListener("click", closeMobileSidebar);
  if (els.btnNewSession) els.btnNewSession.addEventListener("click", createNewSession);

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

  els.composerForm.addEventListener("submit", async (ev) => {
    ev.preventDefault();
    if (state.busy) return;
    const prompt = els.promptInput.value.trim();
    if (!prompt) return;

    state.viewingSessionId = null;
    renderHistoryList();
    appendUserMessage(prompt, true);
    els.promptInput.value = "";
    els.promptInput.style.height = "auto";
    setTurnBusy(true);
    showThinking(state.planOnly ? "Planning your request" : "Rubik is thinking");

    const res = await apiPost(`/sessions/${encodeURIComponent(sessionId)}/turns`, {
      prompt,
      plan_only: state.planOnly
    });
    if (!res.ok) {
      setTurnBusy(false);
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

  document.addEventListener("keydown", (ev) => {
    if ((ev.ctrlKey || ev.metaKey) && ev.key.toLowerCase() === "k") {
      ev.preventDefault();
      if (isPaletteOpen()) closePalette();
      else openPalette();
      return;
    }

    if (ev.key === "/" && !isPaletteOpen() && !ev.ctrlKey && !ev.metaKey && !ev.altKey) {
      const target = ev.target;
      const tag = target && target.tagName ? target.tagName.toLowerCase() : "";
      if (tag !== "input" && tag !== "textarea" && tag !== "select" && !(target && target.isContentEditable)) {
        ev.preventDefault();
        if (els.promptInput) els.promptInput.focus();
        return;
      }
    }

    if (ev.key !== "Escape") return;
    if (isPaletteOpen()) {
      closePalette();
      ev.preventDefault();
      return;
    }
    if (els.btnStop && !els.btnStop.classList.contains("hidden") && !els.btnStop.disabled) {
      ev.preventDefault();
      els.btnStop.click();
      return;
    }

    if (appEl.classList.contains("sidebar-open")) {
      closeMobileSidebar();
      if (els.btnMenu) els.btnMenu.focus();
      ev.preventDefault();
      return;
    }

    if (window.innerWidth <= 1024 && !appEl.classList.contains("diff-collapsed")) {
      setDiffPaneOpen(false);
      if (els.btnToggleDiff) els.btnToggleDiff.focus();
      ev.preventDefault();
      return;
    }

    let dismissed = false;
    if (els.conflictBanner && !els.conflictBanner.classList.contains("hidden")) {
      hideConflicts();
      dismissed = true;
    }
    const errorNotices = els.timeline ? els.timeline.querySelectorAll(".notice-error") : [];
    if (errorNotices.length > 0) {
      errorNotices.forEach((el) => el.remove());
      dismissed = true;
    }
    if (dismissed) ev.preventDefault();
  });

  if (els.btnThemeToggle) els.btnThemeToggle.addEventListener("click", toggleTheme);
  if (els.btnOpenPalette) els.btnOpenPalette.addEventListener("click", openPalette);
  if (els.palette) {
    els.palette.addEventListener("click", (ev) => {
      if (ev.target === els.palette) closePalette();
    });
    els.palette.addEventListener("keydown", (ev) => {
      if (ev.key !== "Tab") return;
      const focusable = Array.from(els.palette.querySelectorAll("button:not([disabled]), input:not([disabled])"));
      if (focusable.length === 0) return;
      const first = focusable[0];
      const last = focusable[focusable.length - 1];
      if (!els.palette.contains(document.activeElement)) {
        ev.preventDefault();
        first.focus();
      } else if (ev.shiftKey && document.activeElement === first) {
        ev.preventDefault();
        last.focus();
      } else if (!ev.shiftKey && document.activeElement === last) {
        ev.preventDefault();
        first.focus();
      }
    });
  }
  if (els.paletteInput) {
    els.paletteInput.addEventListener("input", () => {
      state.paletteIndex = 0;
      renderPalette();
    });
    els.paletteInput.addEventListener("keydown", (ev) => {
      if (ev.key === "ArrowDown") {
        ev.preventDefault();
        state.paletteIndex = Math.min(state.paletteIndex + 1, state.paletteItems.length - 1);
        renderPaletteActive();
      } else if (ev.key === "ArrowUp") {
        ev.preventDefault();
        state.paletteIndex = Math.max(state.paletteIndex - 1, 0);
        renderPaletteActive();
      } else if (ev.key === "Enter") {
        ev.preventDefault();
        runPaletteItem(state.paletteIndex);
      }
    });
  }
  if (els.historySearch) {
    els.historySearch.addEventListener("input", () => {
      state.historyQuery = els.historySearch.value;
      if (state.historySearchTimer !== null) window.clearTimeout(state.historySearchTimer);
      state.historySearchTimer = window.setTimeout(() => {
        state.historySearchTimer = null;
        renderHistoryList();
      }, 120);
    });
  }

  if (els.btnToggleDiff) {
    els.btnToggleDiff.addEventListener("click", () => {
      setDiffPaneOpen(appEl.classList.contains("diff-collapsed"));
    });
  }
  if (els.btnCloseDiff) {
    els.btnCloseDiff.addEventListener("click", () => setDiffPaneOpen(false));
  }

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

  els.btnApplyAll.addEventListener("click", () => applyBuffer(false));
  els.btnDiscardAll.addEventListener("click", () => {
    if (els.btnDiscardAll._confirmTimer) {
      clearTimeout(els.btnDiscardAll._confirmTimer);
      els.btnDiscardAll._confirmTimer = null;
    }
    if (els.btnDiscardAll.dataset.confirming) {
      els.btnDiscardAll.textContent = "Discard all";
      delete els.btnDiscardAll.dataset.confirming;
      discardBuffer();
      return;
    }
    els.btnDiscardAll.dataset.confirming = "true";
    els.btnDiscardAll.textContent = "Really discard?";
    els.btnDiscardAll._confirmTimer = window.setTimeout(() => {
      els.btnDiscardAll._confirmTimer = null;
      if (els.btnDiscardAll && els.btnDiscardAll.dataset.confirming) {
        els.btnDiscardAll.textContent = "Discard all";
        delete els.btnDiscardAll.dataset.confirming;
      }
    }, 3000);
  });
  els.btnForceApply.addEventListener("click", () => applyBuffer(true));
  els.btnCancelConflict.addEventListener("click", () => hideConflicts());

  els.btnUnified.addEventListener("click", () => {
    state.diffFormat = "line-by-line";
    els.btnUnified.classList.add("active");
    els.btnUnified.setAttribute("aria-pressed", "true");
    els.btnSbs.classList.remove("active");
    els.btnSbs.setAttribute("aria-pressed", "false");
    renderDiff(state.lastDiff);
  });

  els.btnSbs.addEventListener("click", () => {
    state.diffFormat = "side-by-side";
    els.btnSbs.classList.add("active");
    els.btnSbs.setAttribute("aria-pressed", "true");
    els.btnUnified.classList.remove("active");
    els.btnUnified.setAttribute("aria-pressed", "false");
    renderDiff(state.lastDiff);
  });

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

  window.addEventListener("beforeunload", disconnectEvents);

  applyTheme(readStoredTheme());
  restoreSidebarPreference();
  setGreeting();
  connectEvents();
  hydrateActiveSession();
  refreshBuffer();
  refreshModels();
  refreshHistory();
  refreshSubagents();
  updateSendState();
  if (els.promptInput && window.innerWidth > 640) els.promptInput.focus();
})();
