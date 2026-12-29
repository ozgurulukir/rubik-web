// Virtual buffer: diff2html viewer, Unified/Split toggle, scroll-to-file, and htmx panel sync.

import { els, state, getActiveSessionId } from "./context.js";
import { escapeHtml, prefersReducedMotion } from "./util.js";
import { setDiffPaneOpen, openPaneTab } from "./pane.js";
import { closeMobileSidebar } from "./sidebar.js";
import { resetNewSessionConfirm } from "./sessions.js";

const DISCARD_CONFIRM_MS = 3000;

export function scrollToDiffFile(relPath) {
  const viewer = document.getElementById("diff-viewer") || els.diffViewer;
  if (!viewer || !relPath || viewer.getClientRects().length === 0) return;
  const headers = viewer.querySelectorAll(".d2h-file-name");
  const texts = Array.from(headers, (h) => (h.textContent || "").trim());
  // Prefer an exact path match so "a.rb" never jumps to "data.rb";
  // fall back to substring only for rename headers ("old → new").
  let idx = texts.findIndex((t) => t === relPath || t.endsWith(`/${relPath}`));
  if (idx === -1) idx = texts.findIndex((t) => t.includes(relPath));
  if (idx === -1) return;
  const wrapper = headers[idx].closest(".d2h-file-wrapper") || headers[idx];
  const viewerRect = viewer.getBoundingClientRect();
  const wrapperRect = wrapper.getBoundingClientRect();
  const padTop = parseFloat(window.getComputedStyle(viewer).paddingTop) || 0;
  // Scroll only #diff-viewer so jumping to a file can never scroll ancestor
  // containers such as .workspace-shell (even when overflow: hidden).
  const targetTop = Math.max(0, viewer.scrollTop + (wrapperRect.top - viewerRect.top) - viewer.clientTop - padTop);
  viewer.scrollTo({
    top: targetTop,
    behavior: prefersReducedMotion() ? "auto" : "smooth"
  });
}

export function applyBufferState(dirtyFiles) {
  const prevCount = state.dirtyFiles.length;
  state.dirtyFiles = Array.isArray(dirtyFiles) ? dirtyFiles : [];
  const count = state.dirtyFiles.length;
  const hasDirty = count > 0;

  if (prevCount === 0 && count > 0 && state.diffAutoOpenPending) {
    state.diffAutoOpenPending = false;
    setDiffPaneOpen(true);
  }
  if (count === 0 && !state.busy) state.diffAutoOpenPending = false;
  if (!hasDirty) {
    resetNewSessionConfirm();
    resetDiscardAllConfirm();
  }

  const strip = document.getElementById("diff-files-strip");
  if (strip) strip.classList.toggle("hidden", !hasDirty);
  const toggleBtn = document.getElementById("btn-toggle-diff");
  if (toggleBtn) toggleBtn.classList.toggle("has-changes", hasDirty);
}

export function renderDiff(diffText) {
  const nextDiff = diffText || "";
  if (nextDiff === state.lastDiff && state.diffFormat === state.lastDiffFormat) return;
  state.lastDiff = nextDiff;
  state.lastDiffFormat = state.diffFormat;
  const viewer = document.getElementById("diff-viewer") || els.diffViewer;
  if (!viewer) return;
  if (!state.lastDiff.trim()) {
    viewer.innerHTML = `
      <div class="diff-empty">
        <div class="diff-empty-icon" aria-hidden="true">
          <svg width="22" height="22" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"><path d="M12 3v18"/><path d="m8 7-4 5 4 5"/><path d="m16 7 4 5-4 5"/></svg>
        </div>
        <div class="diff-empty-title">No staged buffer changes</div>
        <div class="diff-empty-sub">Shows pending virtual buffer edits before they touch disk (active when Auto-apply is Manual).</div>
      </div>
    `;
    return;
  }

  if (window.Diff2Html && typeof window.Diff2Html.html === "function") {
    viewer.innerHTML = window.Diff2Html.html(state.lastDiff, {
      drawFileList: false,
      matching: "lines",
      outputFormat: state.diffFormat
    });
  } else {
    viewer.innerHTML = `<pre class="tool-pre">${escapeHtml(state.lastDiff)}</pre>`;
  }
}

export async function refreshBuffer() {
  const seq = ++state.bufferRequestSeq;
  if (state.bufferAbort) state.bufferAbort.abort();
  const controller = typeof AbortController === "function" ? new AbortController() : null;
  state.bufferAbort = controller;
  try {
    const headers = {};
    if (state.bufferEtag) headers["If-None-Match"] = state.bufferEtag;
    const res = await fetch(`/sessions/${encodeURIComponent(getActiveSessionId())}/buffer`, {
      headers,
      ...(controller ? { signal: controller.signal } : {})
    });
    if (seq !== state.bufferRequestSeq) return;
    if (res.status === 304) return;
    if (!res.ok) return;
    const data = await res.json();
    if (seq !== state.bufferRequestSeq) return;
    applyBufferState(data.dirty_files);
    renderDiff(data.diff);
    const etag = res.headers.get("ETag");
    if (etag) state.bufferEtag = etag;
  } catch (_err) {
    // Ignore transient network errors and aborted superseded requests.
  } finally {
    if (state.bufferAbort === controller) state.bufferAbort = null;
  }
}

export function hideConflicts() {
  const banner = document.getElementById("conflict-banner");
  const list = document.getElementById("conflict-list");
  if (banner) banner.classList.add("hidden");
  if (list) list.innerHTML = "";
}

function resetDiscardConfirm(btn) {
  if (!btn) return;
  if (btn._confirmTimer) {
    clearTimeout(btn._confirmTimer);
    btn._confirmTimer = null;
  }
  btn.textContent = "Discard all";
  btn.classList.remove("confirming");
  delete btn.dataset.confirming;
}

export function resetDiscardAllConfirm() {
  resetDiscardConfirm(document.getElementById("btn-discard-all") || els.btnDiscardAll);
}

export function bindBuffer() {
  if (els.btnUnified && els.btnUnified.dataset.rubikBound !== "true") {
    els.btnUnified.dataset.rubikBound = "true";
    els.btnUnified.addEventListener("click", () => {
      state.diffFormat = "line-by-line";
      els.btnUnified.classList.add("active");
      els.btnUnified.setAttribute("aria-pressed", "true");
      if (els.btnSbs) {
        els.btnSbs.classList.remove("active");
        els.btnSbs.setAttribute("aria-pressed", "false");
      }
      renderDiff(state.lastDiff);
    });
  }

  if (els.btnSbs && els.btnSbs.dataset.rubikBound !== "true") {
    els.btnSbs.dataset.rubikBound = "true";
    els.btnSbs.addEventListener("click", () => {
      state.diffFormat = "side-by-side";
      els.btnSbs.classList.add("active");
      els.btnSbs.setAttribute("aria-pressed", "true");
      if (els.btnUnified) {
        els.btnUnified.classList.remove("active");
        els.btnUnified.setAttribute("aria-pressed", "false");
      }
      renderDiff(state.lastDiff);
    });
  }

  if (bindBuffer._docBound) return;
  bindBuffer._docBound = true;

  document.addEventListener("click", (ev) => {
    const jumpBtn = ev.target.closest("[data-jump-path]");
    if (jumpBtn) {
      const path = jumpBtn.getAttribute("data-jump-path");
      if (jumpBtn.classList.contains("file-item-btn")) {
        openPaneTab("changes");
        closeMobileSidebar();
      }
      scrollToDiffFile(path);
      return;
    }
    if (ev.target.closest("#btn-cancel-conflict")) hideConflicts();
  });

  document.addEventListener("htmx:before:request", (ev) => {
    const src = ev && ev.detail && ev.detail.ctx && ev.detail.ctx.sourceElement;
    if (!src || src.dataset.confirmDiscard !== "true") return;
    if (!src.dataset.confirming) {
      ev.preventDefault();
      if (src._confirmTimer) clearTimeout(src._confirmTimer);
      src.dataset.confirming = "true";
      src.classList.add("confirming");
      src.textContent = "Really discard?";
      src._confirmTimer = window.setTimeout(() => resetDiscardConfirm(src), DISCARD_CONFIRM_MS);
      return;
    }
    resetDiscardConfirm(src);
  });
}
