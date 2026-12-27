(() => {
  "use strict";

  const THEME_STORAGE_KEY = "rubik-web-theme";
  const THEME_ICON_SUN = '<svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" aria-hidden="true"><circle cx="12" cy="12" r="4"/><path d="M12 2v2M12 20v2M4.9 4.9l1.4 1.4M17.7 17.7l1.4 1.4M2 12h2M20 12h2M4.9 19.1l1.4-1.4M17.7 6.3l1.4-1.4"/></svg>';
  const THEME_ICON_MOON = '<svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M21 12.8A9 9 0 1 1 11.2 3a7 7 0 0 0 9.8 9.8z"/></svg>';
  const CHEVRON_ICON = '<svg class="tool-chevron" width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="m9 18 6-6-6-6"/></svg>';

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
    turnStatus: document.getElementById("turn-status"),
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
    btnSend: document.getElementById("btn-send"),
    btnStop: document.getElementById("btn-stop"),
    btnRefresh: document.getElementById("btn-refresh-buffer"),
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
    modelSelect: document.getElementById("model-select"),
    historyList: document.getElementById("session-history-list"),
    btnRefreshHistory: document.getElementById("btn-refresh-history"),
    subagentsGroup: document.getElementById("sidebar-subagents-group"),
    subagentCount: document.getElementById("subagent-count"),
    subagentList: document.getElementById("subagent-activity-list"),
    btnRefreshSubagents: document.getElementById("btn-refresh-subagents"),
    btnThemeToggle: document.getElementById("btn-theme-toggle"),
    toastContainer: document.getElementById("toast-container")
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
    resumedFrom: null
  };

  function escapeHtml(str) {
    return String(str)
      .replace(/&/g, "&amp;")
      .replace(/</g, "&lt;")
      .replace(/>/g, "&gt;")
      .replace(/"/g, "&quot;")
      .replace(/'/g, "&#39;");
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
    toast.textContent = message;
    els.toastContainer.appendChild(toast);
    window.setTimeout(() => {
      toast.style.opacity = "0";
      toast.style.transition = "opacity 160ms ease";
      window.setTimeout(() => toast.remove(), 180);
    }, 3000);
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

  function setTurnBusy(busy) {
    state.busy = busy;
    document.querySelectorAll(".history-resume").forEach((btn) => { btn.disabled = busy; });
    if (els.btnNewSession) els.btnNewSession.disabled = busy;
    els.btnSend.disabled = busy;
    els.btnSend.classList.toggle("hidden", busy);
    if (els.btnStop) {
      els.btnStop.disabled = !busy;
      els.btnStop.classList.toggle("hidden", !busy);
    }
    els.turnStatus.textContent = busy ? "Running" : "Idle";
    els.turnStatus.className = `status-pill ${busy ? "status-running" : "status-idle"}`;
  }

  function appendUserMessage(prompt, forceScroll = true) {
    clearTimelineEmpty();
    if (!state.hasCustomTitle) setConversationTitle(prompt);
    const card = document.createElement("article");
    card.className = "message message-user";
    card.innerHTML = `<div class="message-role">You</div><div class="message-body"></div>`;
    card.querySelector(".message-body").innerHTML = renderMarkdown(prompt);
    els.timeline.appendChild(card);
    scrollTimeline(forceScroll);
  }

  function ensureAssistantMessage() {
    if (state.currentAssistantEl) return state.currentAssistantEl;
    clearTimelineEmpty();

    const card = document.createElement("article");
    card.className = "message message-assistant";
    card.innerHTML = `<div class="message-role">Rubik</div><div class="message-body"></div>`;
    els.timeline.appendChild(card);
    state.currentAssistantEl = card;
    state.currentAssistantText = "";
    return card;
  }

  function appendNotice(text, kind) {
    clearTimelineEmpty();
    const div = document.createElement("div");
    div.className = `notice notice-${kind}`;
    div.textContent = text;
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

  function upsertToolCard(data, isResult) {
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
            <span class="tool-name"></span>
            <span class="tool-preview"></span>
            <span class="badge badge-muted tool-status">running</span>
          </summary>
          <div class="tool-section tool-args-section">
            <div class="tool-section-label">Arguments</div>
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
    card.querySelector(".tool-name").textContent = name;

    const rawArgs = data.arguments !== undefined ? data.arguments : data.args;
    if (!isResult && rawArgs !== undefined) {
      card.querySelector(".tool-args").textContent = formatJson(rawArgs);
      const preview = extractToolPreview(rawArgs);
      if (preview) card.querySelector(".tool-preview").textContent = preview;
    }

    if (isResult) {
      entry.done = true;
      const statusBadge = card.querySelector(".tool-status");
      const isError = Boolean(data.error || data.status === "error");
      statusBadge.textContent = isError ? "error" : "done";
      statusBadge.className = `badge ${isError ? "badge-error" : "badge-success"} tool-status`;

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
      const badge = entry.el.querySelector(".tool-status");
      if (!badge) return;
      badge.textContent = finalStatus;
      badge.className = `badge ${finalStatus === "done" ? "badge-success" : "badge-muted"} tool-status`;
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
      <pre class="tool-pre approval-details hidden"></pre>
      <div class="approval-options hidden"></div>
      <div class="approval-answer-row hidden">
        <input type="text" class="approval-input" placeholder="Type your answer..." />
        <button type="button" class="btn btn-primary btn-sm approval-submit">Submit</button>
      </div>
      <div class="approval-actions"></div>
    `;

    card.querySelector(".approval-kind").textContent = kind;
    card.querySelector(".approval-title").textContent = data.title || "Approval requested";

    if (details) {
      const detailsEl = card.querySelector(".approval-details");
      detailsEl.textContent = details;
      detailsEl.classList.remove("hidden");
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

  function scrollToDiffFile(relPath) {
    const headers = els.diffViewer.querySelectorAll(".d2h-file-name");
    for (const header of headers) {
      const text = (header.textContent || "").trim();
      if (text === relPath || text.endsWith(`/${relPath}`) || text.includes(relPath)) {
        const wrapper = header.closest(".d2h-file-wrapper") || header;
        wrapper.scrollIntoView({ behavior: "smooth", block: "start" });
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

  function renderDirtyFiles(files) {
    state.dirtyFiles = Array.isArray(files) ? files : [];
    const count = state.dirtyFiles.length;
    const hasDirty = count > 0;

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
        row.querySelector(".diff-file-jump").addEventListener("click", () => scrollToDiffFile(relPath));
        row.querySelector(".diff-file-apply").addEventListener("click", () => applyBuffer(false, [relPath]));
        row.querySelector(".diff-file-discard").addEventListener("click", () => discardBuffer([relPath]));
        els.diffFilesStrip.appendChild(row);
      });
    }
  }

  function renderDiff(diffText) {
    state.lastDiff = diffText || "";
    if (!state.lastDiff.trim()) {
      els.diffViewer.innerHTML = `
        <div class="diff-empty">
          <div class="diff-empty-title">No staged edits yet</div>
          <div class="diff-empty-sub">When Rubik edits files, diffs appear here for review before writing to disk.</div>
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
      const res = await fetch(`/sessions/${encodeURIComponent(sessionId)}/buffer`);
      if (!res.ok) return;
      const data = await res.json();
      renderDirtyFiles(data.dirty_files);
      renderDiff(data.diff);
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
      showToast(n === 1 ? "Applied 1 file to disk" : `Applied ${n} files to disk`, "success");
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
      showToast(n === 1 ? "Discarded 1 staged file" : `Discarded ${n} staged files`, "warning");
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
    };

    source.onerror = () => {
      const closed = source.readyState === EventSource.CLOSED;
      els.sseStatus.textContent = closed ? "Disconnected" : "Reconnecting";
      els.sseStatus.className = `connection-badge ${closed ? "status-error" : "status-connecting"}`;
    };

    const parseData = (ev) => {
      try {
        return JSON.parse(ev.data);
      } catch (_err) {
        return { text: ev.data };
      }
    };

    source.addEventListener("turn_started", () => {
      setTurnBusy(true);
      state.currentAssistantEl = null;
      state.currentAssistantText = "";
    });

    source.addEventListener("chunk", (ev) => {
      const data = parseData(ev);
      const text = data.text || data.content || data.delta || "";
      if (!text) return;
      const card = ensureAssistantMessage();
      state.currentAssistantText += text;
      card.querySelector(".message-body").innerHTML = renderMarkdown(state.currentAssistantText);
      scrollTimeline();
    });

    source.addEventListener("chunk_end", () => {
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
      state.currentAssistantEl = null;
      state.currentAssistantText = "";
      finalizeRunningTools("done");
      setTurnBusy(false);
      refreshBuffer();
      refreshHistory();
    });

    source.addEventListener("turn_cancelled", () => {
      state.currentAssistantEl = null;
      state.currentAssistantText = "";
      finalizeRunningTools("cancelled");
      setTurnBusy(false);
      appendNotice("Turn cancelled.", "warning");
      refreshBuffer();
    });

    source.addEventListener("turn_error", (ev) => {
      const data = parseData(ev);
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
    } catch (_err) {
      // Ignore transient network errors.
    }
  }

  function renderTranscriptMessages(messages) {
    state.currentAssistantEl = null;
    state.currentAssistantText = "";
    state.toolCards.clear();
    state.runningTools = [];
    state.approvalCards.clear();
    els.timeline.innerHTML = "";

    const displayable = messages.filter((m) => (m.role === "user" || m.role === "assistant") && (m.content || "").trim());
    if (displayable.length === 0) {
      els.timeline.innerHTML = '<div class="timeline-empty"><div class="diff-empty-sub">No messages in this session yet.</div></div>';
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
    try {
      const res = await fetch(`/sessions/${encodeURIComponent(targetSessionId)}/transcript`);
      if (!res.ok) {
        showToast(`Failed to load transcript for ${targetSessionId}`, "error");
        return;
      }
      const data = await res.json();
      state.hasCustomTitle = false;
      renderTranscriptMessages(Array.isArray(data.messages) ? data.messages : []);
      if (targetSessionId !== sessionId) {
        appendNotice(`Previewing read-only transcript (${targetSessionId}). Click Resume in the sidebar to continue it.`, "warning");
      }
      closeMobileSidebar();
    } catch (_err) {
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
    state.hasCustomTitle = false;
    renderTranscriptMessages(Array.isArray(res.data.messages) ? res.data.messages : []);
    refreshHistory();
    showToast(`Resumed conversation (${res.data.message_count} messages)`, "success");
  }

  async function createNewSession() {
    if (state.busy) return;
    if (els.btnNewSession) els.btnNewSession.disabled = true;
    const res = await apiPost("/sessions", {});
    if (!res.ok) {
      if (els.btnNewSession) els.btnNewSession.disabled = false;
      showToast(res.data.error || "Could not start new conversation", "error");
      return;
    }
    window.location.reload();
  }

  async function refreshHistory() {
    if (!els.historyList) return;
    try {
      const res = await fetch("/sessions");
      if (!res.ok) return;
      const data = await res.json();
      const sessions = Array.isArray(data.sessions) ? data.sessions : [];

      els.historyList.innerHTML = "";
      if (sessions.length === 0) {
        const li = document.createElement("li");
        li.className = "list-empty";
        li.textContent = "No past conversations";
        els.historyList.appendChild(li);
        return;
      }

      sessions.forEach((entry) => {
        const li = document.createElement("li");
        const isCurrent = entry.id === sessionId || entry.active;
        li.className = `history-item${isCurrent ? " is-active" : ""}`;
        const label = (entry.last_prompt || "").trim() || `Session ${entry.id.slice(0, 8)}`;
        li.innerHTML = `
          <button type="button" class="history-link" title="${escapeHtml(entry.id)}">
            <span class="history-preview">${escapeHtml(label)}</span>
            <span class="history-meta">${escapeHtml(entry.id.slice(0, 14))}</span>
          </button>
          ${isCurrent ? '<span class="active-dot" title="Active session"></span>' : '<button type="button" class="btn btn-ghost btn-xs history-resume" title="Resume this conversation">Resume</button>'}
        `;
        li.querySelector(".history-link").addEventListener("click", () => viewTranscript(entry.id));
        const resumeBtn = li.querySelector(".history-resume");
        if (resumeBtn) {
          resumeBtn.disabled = state.busy === true;
          resumeBtn.addEventListener("click", (ev) => {
            ev.stopPropagation();
            resumeSession(entry.id);
          });
        }
        els.historyList.appendChild(li);
      });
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
    } else {
      const collapsed = appEl.classList.toggle("sidebar-collapsed");
      if (els.btnMenu) els.btnMenu.setAttribute("aria-expanded", String(!collapsed));
    }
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

  els.composerForm.addEventListener("submit", async (ev) => {
    ev.preventDefault();
    if (state.busy) return;
    const prompt = els.promptInput.value.trim();
    if (!prompt) return;

    appendUserMessage(prompt, true);
    els.promptInput.value = "";
    els.promptInput.style.height = "auto";
    setTurnBusy(true);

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
    if ((ev.ctrlKey || ev.metaKey) && ev.key === "Enter") {
      ev.preventDefault();
      els.composerForm.requestSubmit();
    }
  });

  document.addEventListener("keydown", (ev) => {
    if (ev.key !== "Escape") return;
    if (els.btnStop && !els.btnStop.classList.contains("hidden") && !els.btnStop.disabled) {
      ev.preventDefault();
      els.btnStop.click();
      return;
    }

    if (appEl.classList.contains("sidebar-open")) {
      closeMobileSidebar();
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
  if (els.btnRefresh) els.btnRefresh.addEventListener("click", refreshBuffer);
  if (els.btnRefreshHistory) els.btnRefreshHistory.addEventListener("click", refreshHistory);
  if (els.btnRefreshSubagents) els.btnRefreshSubagents.addEventListener("click", refreshSubagents);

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
  els.btnDiscardAll.addEventListener("click", () => discardBuffer());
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
      showToast(`Switched to ${res.data.active_model || payload.model}`, "info");
    });
  }

  document.querySelectorAll(".suggestion-card").forEach((card) => {
    card.addEventListener("click", () => {
      const prompt = card.getAttribute("data-prompt") || "";
      if (!els.promptInput) return;
      els.promptInput.value = prompt;
      els.promptInput.focus();
      els.promptInput.dispatchEvent(new Event("input"));
    });
  });

  if (els.promptInput) {
    const autoGrow = () => {
      els.promptInput.style.height = "auto";
      els.promptInput.style.height = `${Math.min(els.promptInput.scrollHeight, 200)}px`;
    };
    els.promptInput.addEventListener("input", autoGrow);
  }

  window.addEventListener("beforeunload", disconnectEvents);

  applyTheme(readStoredTheme());
  connectEvents();
  hydrateActiveSession();
  refreshBuffer();
  refreshModels();
  refreshHistory();
  refreshSubagents();
})();
