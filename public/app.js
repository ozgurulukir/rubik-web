(() => {
  "use strict";

  const appEl = document.getElementById("app");
  if (!appEl) return;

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
    btnUnified: document.getElementById("btn-diff-unified"),
    btnSbs: document.getElementById("btn-diff-sbs"),
    btnApplyAll: document.getElementById("btn-apply-all"),
    btnDiscardAll: document.getElementById("btn-discard-all"),
    conflictBanner: document.getElementById("conflict-banner"),
    conflictList: document.getElementById("conflict-list"),
    btnForceApply: document.getElementById("btn-force-apply"),
    btnCancelConflict: document.getElementById("btn-cancel-conflict"),
    diffViewer: document.getElementById("diff-viewer")
  };

  const state = {
    diffFormat: "line-by-line",
    lastDiff: "",
    dirtyFiles: [],
    currentAssistantEl: null,
    currentAssistantText: "",
    toolCards: new Map()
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
      const href = sanitizeUrl(token.href);
      const label = escapeHtml(token.text || href);
      if (!href) return label;
      return `<a href="${escapeHtml(href)}" rel="noopener noreferrer" target="_blank">${label}</a>`;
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

  function scrollTimeline() {
    els.timeline.scrollTop = els.timeline.scrollHeight;
  }

  function setTurnBusy(busy) {
    els.btnSend.disabled = busy;
    if (els.btnStop) {
      els.btnStop.disabled = !busy;
      els.btnStop.classList.toggle("hidden", !busy);
    }
    els.turnStatus.textContent = busy ? "Running" : "Idle";
    els.turnStatus.className = `status-pill ${busy ? "status-running" : "status-idle"}`;
  }

  function appendUserMessage(prompt) {
    const card = document.createElement("article");
    card.className = "message message-user";
    card.innerHTML = `<div class="message-role">You</div><div class="message-body"></div>`;
    card.querySelector(".message-body").innerHTML = renderMarkdown(prompt);
    els.timeline.appendChild(card);
    scrollTimeline();
  }

  function ensureAssistantMessage() {
    if (state.currentAssistantEl) return state.currentAssistantEl;

    const card = document.createElement("article");
    card.className = "message message-assistant";
    card.innerHTML = `<div class="message-role">Rubik</div><div class="message-body"></div>`;
    els.timeline.appendChild(card);
    state.currentAssistantEl = card;
    state.currentAssistantText = "";
    return card;
  }

  function appendNotice(text, kind) {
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

  async function apiPost(path, body) {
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
  }

  function renderDirtyFiles(files) {
    state.dirtyFiles = Array.isArray(files) ? files : [];
    els.dirtyCount.textContent = String(state.dirtyFiles.length);
    const hasDirty = state.dirtyFiles.length > 0;
    els.btnApplyAll.disabled = !hasDirty;
    els.btnDiscardAll.disabled = !hasDirty;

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
      li.innerHTML = `<span class="file-name"></span><span class="badge badge-dirty">M</span>`;
      li.querySelector(".file-name").textContent = relPath;
      li.title = relPath;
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
    const res = await fetch(`/sessions/${encodeURIComponent(sessionId)}/buffer`);
    if (!res.ok) return;
    const data = await res.json();
    renderDirtyFiles(data.dirty_files);
    renderDiff(data.diff);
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

  function connectEvents() {
    const source = new EventSource(`/sessions/${encodeURIComponent(sessionId)}/events`);

    source.onopen = () => {
      els.sseStatus.textContent = "Connected";
      els.sseStatus.className = "status-pill status-connected";
    };

    source.onerror = () => {
      els.sseStatus.textContent = "Reconnecting";
      els.sseStatus.className = "status-pill status-connecting";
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
  }

  els.composerForm.addEventListener("submit", async (ev) => {
    ev.preventDefault();
    const prompt = els.promptInput.value.trim();
    if (!prompt) return;

    appendUserMessage(prompt);
    els.promptInput.value = "";
    setTurnBusy(true);

    const res = await apiPost(`/sessions/${encodeURIComponent(sessionId)}/turns`, { prompt });
    if (!res.ok) {
      setTurnBusy(false);
      appendNotice(res.data.error || `Request failed (${res.status})`, "error");
    }
  });

  els.promptInput.addEventListener("keydown", (ev) => {
    if ((ev.ctrlKey || ev.metaKey) && ev.key === "Enter") {
      els.composerForm.requestSubmit();
    }
  });

  els.btnRefresh.addEventListener("click", () => refreshBuffer());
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
    els.btnSbs.classList.remove("active");
    renderDiff(state.lastDiff);
  });

  els.btnSbs.addEventListener("click", () => {
    state.diffFormat = "side-by-side";
    els.btnSbs.classList.add("active");
    els.btnUnified.classList.remove("active");
    renderDiff(state.lastDiff);
  });

  connectEvents();
  refreshBuffer();
})();
