(() => {
  "use strict";

  const THEME_ICON_SUN = '<svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" aria-hidden="true"><circle cx="12" cy="12" r="4"/><path d="M12 2v2M12 20v2M4.9 4.9l1.4 1.4M17.7 17.7l1.4 1.4M2 12h2M20 12h2M4.9 19.1l1.4-1.4M17.7 6.3l1.4-1.4"/></svg>';
  const THEME_ICON_MOON = '<svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M21 12.8A9 9 0 1 1 11.2 3a7 7 0 0 0 9.8 9.8z"/></svg>';

  const appEl = document.getElementById("app");
  if (!appEl) return;

  const menuBtn = document.getElementById("btn-menu");
  if (menuBtn) {
    menuBtn.addEventListener("click", () => {
      const open = appEl.classList.toggle("sidebar-open");
      menuBtn.setAttribute("aria-expanded", String(open));
    });
  }

  const sessionId = appEl.dataset.sessionId;
  const csrfMeta = document.querySelector('meta[name="csrf-token"]');
  const csrfToken = csrfMeta ? csrfMeta.getAttribute("content") : "";

  const els = {
    sseStatus: document.getElementById("sse-status"),
    turnStatus: document.getElementById("turn-status"),
    dirtyCount: document.getElementById("dirty-count"),
    dirtyList: document.getElementById("dirty-files-list"),
    timeline: document.getElementById("timeline"),
    composerForm: document.getElementById("composer-form"),
    promptInput: document.getElementById("prompt-input"),
    btnSend: document.getElementById("btn-send"),
    btnStop: document.getElementById("btn-stop"),
    btnRefresh: document.getElementById("btn-refresh-buffer"),
    btnToggleDiff: document.getElementById("btn-toggle-diff"),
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
    subagentCount: document.getElementById("subagent-count"),
    subagentList: document.getElementById("subagent-activity-list"),
    btnRefreshSubagents: document.getElementById("btn-refresh-subagents"),
    btnThemeToggle: document.getElementById("btn-theme-toggle")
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
    approvalCards: new Map()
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
      const lang = typeof token === "object" && token.lang ? token.lang : "";
      if (window.hljs) {
        try {
          const highlighted = lang && window.hljs.getLanguage(lang)
            ? window.hljs.highlight(code, { language: lang }).value
            : window.hljs.highlightAuto(code).value;
          return `<pre><code class="hljs">${highlighted}</code></pre>`;
        } catch (_err) {
          return `<pre><code>${escapeHtml(code)}</code></pre>`;
        }
      }
      return `<pre><code>${escapeHtml(code)}</code></pre>`;
    };

    return window.marked.parse(raw, { renderer, gfm: true, breaks: true });
  }

  function clearTimelineEmpty() {
    const empty = els.timeline.querySelector(".timeline-empty");
    if (empty) empty.remove();
  }

  function scrollTimeline() {
    els.timeline.scrollTop = els.timeline.scrollHeight;
  }

  function setTurnBusy(busy) {
    state.busy = busy;
    document.querySelectorAll(".history-resume").forEach((btn) => { btn.disabled = busy; });
    els.btnSend.disabled = busy;
    if (els.btnStop) {
      els.btnStop.disabled = !busy;
      els.btnStop.classList.toggle("hidden", !busy);
    }
    els.turnStatus.textContent = busy ? "Running" : "Idle";
    els.turnStatus.className = `status-pill ${busy ? "status-running" : "status-idle"}`;
  }

  function appendUserMessage(prompt) {
    clearTimelineEmpty();
    const card = document.createElement("article");
    card.className = "message message-user";
    card.innerHTML = `<div class="message-role">You</div><div class="message-body"></div>`;
    card.querySelector(".message-body").innerHTML = renderMarkdown(prompt);
    els.timeline.appendChild(card);
    scrollTimeline();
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

  function upsertToolCard(data, isResult) {
    const key = data.tool_call_id || data.id || data.name || `tool-${Date.now()}`;
    let card = state.toolCards.get(key);

    if (!card) {
      card = document.createElement("details");
      card.className = "tool-card";
      card.innerHTML = `
        <summary>
          <span class="tool-name"></span>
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
      `;
      els.timeline.appendChild(card);
      state.toolCards.set(key, card);
    }

    const name = data.name || data.tool || "tool";
    card.querySelector(".tool-name").textContent = name;

    if (!isResult && data.arguments !== undefined) {
      card.querySelector(".tool-args").textContent = formatJson(data.arguments);
    } else if (!isResult && data.args !== undefined) {
      card.querySelector(".tool-args").textContent = formatJson(data.args);
    }

    if (isResult) {
      const statusBadge = card.querySelector(".tool-status");
      const isError = data.error || data.status === "error";
      statusBadge.textContent = isError ? "error" : "done";
      statusBadge.className = `badge ${isError ? "status-error" : "status-connected"} tool-status`;

      const outputSection = card.querySelector(".tool-output-section");
      outputSection.classList.remove("hidden");
      const output = data.output !== undefined ? data.output : data.result;
      card.querySelector(".tool-output").textContent = formatJson(output ?? "");
    }

    scrollTimeline();
  }

  function renderApprovalCard(data) {
    const id = data.id;
    if (!id) return;

    let card = state.approvalCards.get(id);
    if (card) return;

    const kind = data.kind || "approval";
    const isAskUser = kind === "ask_user";
    const options = Array.isArray(data.options) ? data.options : [];
    const details = data.details && Object.keys(data.details).length > 0 ? formatJson(data.details) : "";

    card = document.createElement("article");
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
    scrollTimeline();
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
    statusBadge.className = `badge ${isPositive ? "status-connected" : "status-error"} approval-status`;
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
    els.dirtyCount.textContent = String(state.dirtyFiles.length);
    const hasDirty = state.dirtyFiles.length > 0;
    els.btnApplyAll.disabled = !hasDirty;
    els.btnDiscardAll.disabled = !hasDirty;
    if (els.btnToggleDiff) {
      els.btnToggleDiff.textContent = hasDirty ? `Buffer (${state.dirtyFiles.length})` : "Buffer";
    }

    els.dirtyList.innerHTML = "";
    if (!hasDirty) {
      const li = document.createElement("li");
      li.className = "file-empty";
      li.textContent = "No staged changes";
      els.dirtyList.appendChild(li);
      return;
    }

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

  function renderDiff(diffText) {
    state.lastDiff = diffText || "";
    if (!state.lastDiff.trim()) {
      els.diffViewer.innerHTML = '<div class="diff-empty">Staged edits will appear here before touching disk.</div>';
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

  async function applyBuffer(force) {
    hideConflicts();
    const res = await apiPost(`/sessions/${encodeURIComponent(sessionId)}/buffer/apply`, { force: Boolean(force) });
    if (res.status === 409 && Array.isArray(res.data.conflicts) && res.data.conflicts.length > 0) {
      showConflicts(res.data.conflicts);
    } else if (!res.ok) {
      appendNotice(res.data.error || "Failed to apply buffer changes.", "error");
    }
    await refreshBuffer();
  }

  async function discardBuffer() {
    hideConflicts();
    const res = await apiPost(`/sessions/${encodeURIComponent(sessionId)}/buffer/discard`, {});
    if (!res.ok) {
      appendNotice(res.data.error || "Failed to discard buffer changes.", "error");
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
      els.sseStatus.className = "status-pill status-connected";
    };

    source.onerror = () => {
      const closed = source.readyState === EventSource.CLOSED;
      els.sseStatus.textContent = closed ? "Disconnected" : "Reconnecting";
      els.sseStatus.className = `status-pill ${closed ? "status-error" : "status-connecting"}`;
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
      setTurnBusy(false);
      refreshBuffer();
    });

    source.addEventListener("turn_cancelled", () => {
      state.currentAssistantEl = null;
      state.currentAssistantText = "";
      setTurnBusy(false);
      appendNotice("Turn cancelled.", "warning");
      refreshBuffer();
    });

    source.addEventListener("turn_error", (ev) => {
      const data = parseData(ev);
      state.currentAssistantEl = null;
      state.currentAssistantText = "";
      setTurnBusy(false);
      appendNotice(data.error || "Turn failed.", "error");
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

  els.composerForm.addEventListener("submit", async (ev) => {
    ev.preventDefault();
    if (els.btnSend.disabled) return;
    const prompt = els.promptInput.value.trim();
    if (!prompt) return;

    appendUserMessage(prompt);
    els.promptInput.value = "";
    els.promptInput.style.height = "auto";
    setTurnBusy(true);

    const res = await apiPost(`/sessions/${encodeURIComponent(sessionId)}/turns`, { prompt });
    if (!res.ok) {
      setTurnBusy(false);
      appendNotice(res.data.error || `Request failed (${res.status})`, "error");
    }
  });

  const THEME_STORAGE_KEY = "rubik-web-theme";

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

  if (els.btnThemeToggle) {
    els.btnThemeToggle.addEventListener("click", () => toggleTheme());
  }

  els.btnRefresh.addEventListener("click", () => refreshBuffer());
  if (els.btnToggleDiff) {
    els.btnToggleDiff.addEventListener("click", () => {
      setDiffPaneOpen(appEl.classList.contains("diff-collapsed"));
    });
  }
  if (els.btnStop) {
    els.btnStop.addEventListener("click", async () => {
      els.btnStop.disabled = true;
      const res = await apiPost(`/sessions/${encodeURIComponent(sessionId)}/cancel`, {});
      if (!res.ok) {
        els.btnStop.disabled = false;
        appendNotice(res.data.error || `Cancel failed (${res.status})`, "error");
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
        opt.textContent = entry.provider
          ? `${entry.role}: ${entry.provider}/${entry.name}`
          : `${entry.role}: ${entry.name}`;
        if (entry.role === data.active_role && entry.name === data.active_model) {
          opt.selected = true;
        }
        els.modelSelect.appendChild(opt);
      });

      if (els.activeModel && data.active_model) {
        els.activeModel.textContent = data.active_model;
      }
    } catch (_err) {
      // Ignore transient network errors during background refresh.
    }
  }

  function renderTranscriptMessages(messages) {
    state.currentAssistantEl = null;
    state.currentAssistantText = "";
    state.toolCards.clear();
    state.approvalCards.clear();
    els.timeline.innerHTML = "";
    if (messages.length === 0) {
      els.timeline.innerHTML = '<div class="timeline-empty">No messages in this session.</div>';
      return;
    }
    messages.forEach((msg) => {
      if (msg.role === "user") {
        appendUserMessage(msg.content || "");
      } else if (msg.role === "assistant") {
        const card = document.createElement("article");
        card.className = "message message-assistant";
        card.innerHTML = `<div class="message-role">Rubik</div><div class="message-body"></div>`;
        card.querySelector(".message-body").innerHTML = renderMarkdown(msg.content || "");
        els.timeline.appendChild(card);
      }
    });
    scrollTimeline();
  }

  async function viewTranscript(targetSessionId) {
    try {
      const res = await fetch(`/sessions/${encodeURIComponent(targetSessionId)}/transcript`);
      if (!res.ok) {
        appendNotice(`Failed to load transcript for ${targetSessionId}`, "error");
        return;
      }
      const data = await res.json();
      renderTranscriptMessages(Array.isArray(data.messages) ? data.messages : []);
      appendNotice(`Viewing transcript for session ${targetSessionId}`, "warning");
      scrollTimeline();
    } catch (_err) {
      appendNotice(`Network error loading transcript for ${targetSessionId}`, "error");
    }
  }

  async function resumeSession(sourceSessionId) {
    const res = await apiPost(`/sessions/${encodeURIComponent(sourceSessionId)}/resume`, {
      activate: true
    });
    if (!res.ok) {
      appendNotice(res.data.error || `Failed to resume session ${sourceSessionId}`, "error");
      return;
    }
    if (res.data.activated) {
      window.location.reload();
      return;
    }
    state.resumedFrom = sourceSessionId;
    renderTranscriptMessages(Array.isArray(res.data.messages) ? res.data.messages : []);
    refreshHistory();
    appendNotice(`Resumed session ${sourceSessionId} (${res.data.message_count} messages)`, "warning");
    scrollTimeline();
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
        li.className = "file-empty";
        li.textContent = "No past sessions";
        els.historyList.appendChild(li);
        return;
      }

      sessions.forEach((entry) => {
        const li = document.createElement("li");
        li.className = "history-item";
        const label = entry.last_prompt || entry.id;
        li.innerHTML = `
          <button type="button" class="history-link" title="${escapeHtml(entry.id)}">
            <span class="history-id">${escapeHtml(entry.id)}</span>
            <span class="history-preview">${escapeHtml(label)}</span>
          </button>
          ${entry.active ? '<span class="badge badge-accent">active</span>' : entry.id === state.resumedFrom ? '<span class="badge badge-accent" title="Loaded into the active session">resumed</span>' : '<button type="button" class="btn btn-ghost btn-sm history-resume" title="Load this conversation into the active session">Resume</button>'}
        `;
        li.querySelector(".history-link").addEventListener("click", () => viewTranscript(entry.id));
        const resumeBtn = li.querySelector(".history-resume");
        if (resumeBtn) {
          resumeBtn.disabled = state.busy === true;
          resumeBtn.addEventListener("click", () => resumeSession(entry.id));
        }
        els.historyList.appendChild(li);
      });
    } catch (_err) {
      // Ignore transient network errors during background refresh.
    }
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
        appendNotice(res.data.error || "Failed to switch model", "error");
        return;
      }
      if (els.activeModel && res.data.active_model) {
        els.activeModel.textContent = res.data.active_model;
      }
    });
  }

  function renderSubagents() {
    if (!els.subagentList || !els.subagentCount) return;
    const entries = Array.isArray(state.subagents) ? state.subagents : [];
    els.subagentCount.textContent = String(entries.length);
    els.subagentList.innerHTML = "";

    if (entries.length === 0) {
      const li = document.createElement("li");
      li.className = "file-empty";
      li.textContent = "No subagent activity";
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
      statusEl.className = `badge ${isError ? "status-error" : (isDone ? "status-connected" : "badge-accent")}`;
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
      // Ignore transient network errors during background refresh.
    }
  }

  if (els.btnRefreshHistory) {
    els.btnRefreshHistory.addEventListener("click", () => refreshHistory());
  }

  if (els.btnRefreshSubagents) {
    els.btnRefreshSubagents.addEventListener("click", () => refreshSubagents());
  }

  document.querySelectorAll(".suggestion-chip").forEach((chip) => {
    chip.addEventListener("click", () => {
      const prompt = chip.getAttribute("data-prompt") || "";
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
  refreshBuffer();
  refreshModels();
  refreshHistory();
  refreshSubagents();
})();
