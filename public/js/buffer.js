// Virtual buffer: dirty files, diff viewer, apply/discard, conflicts.

import { els, state, getActiveSessionId } from "./context.js";
import { escapeHtml, prefersReducedMotion } from "./util.js";
import { apiPost } from "./api.js";
import { showToast } from "./toast.js";
import { setDiffPaneOpen } from "./pane.js";
import { resetNewSessionConfirm } from "./sessions.js";

export function scrollToDiffFile(relPath) {
  const headers = els.diffViewer.querySelectorAll(".d2h-file-name");
  const texts = Array.from(headers, (h) => (h.textContent || "").trim());
  // Prefer an exact path match so "a.rb" never jumps to "data.rb";
  // fall back to substring only for rename headers ("old → new").
  let idx = texts.findIndex((t) => t === relPath || t.endsWith(`/${relPath}`));
  if (idx === -1) idx = texts.findIndex((t) => t.includes(relPath));
  if (idx === -1) return;
  const wrapper = headers[idx].closest(".d2h-file-wrapper") || headers[idx];
  wrapper.scrollIntoView({ behavior: prefersReducedMotion() ? "auto" : "smooth", block: "start" });
}

export function renderDirtyFiles(files, stats) {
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
      els.diffStats.textContent = "Nothing staged in buffer — review before applying";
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

export function renderDiff(diffText) {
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
        <div class="diff-empty-title">No staged buffer changes</div>
        <div class="diff-empty-sub">Shows pending virtual buffer edits before they touch disk (active when Auto-apply is Manual).</div>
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
    renderDirtyFiles(data.dirty_files, data.stats);
    renderDiff(data.diff);
    const etag = res.headers.get("ETag");
    if (etag) state.bufferEtag = etag;
  } catch (_err) {
    // Ignore transient network errors and aborted superseded requests.
  } finally {
    if (state.bufferAbort === controller) state.bufferAbort = null;
  }
}

export function showConflicts(conflicts) {
  els.conflictList.innerHTML = "";
  conflicts.forEach((item) => {
    const li = document.createElement("li");
    li.textContent = `${item.path} (${item.reason || "conflict"})`;
    els.conflictList.appendChild(li);
  });
  els.conflictBanner.classList.remove("hidden");
}

export function hideConflicts() {
  els.conflictBanner.classList.add("hidden");
  els.conflictList.innerHTML = "";
}

// Paths of the last apply attempt, so "Force apply" retries only the
// files that conflicted instead of overwriting the whole buffer.
let lastApplyPaths = null;

export async function applyBuffer(force, paths = null) {
  hideConflicts();
  if (!force) lastApplyPaths = Array.isArray(paths) ? paths : null;
  else paths = lastApplyPaths;
  const payload = { force: Boolean(force) };
  if (Array.isArray(paths)) payload.paths = paths;
  const res = await apiPost(`/sessions/${encodeURIComponent(getActiveSessionId())}/buffer/apply`, payload);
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

export async function discardBuffer(paths = null) {
  hideConflicts();
  const payload = Array.isArray(paths) ? { paths } : {};
  const res = await apiPost(`/sessions/${encodeURIComponent(getActiveSessionId())}/buffer/discard`, payload);
  if (!res.ok) {
    showToast(res.data.error || "Failed to discard changes", "error");
  } else {
    const n = Array.isArray(res.data.discarded) ? res.data.discarded.length : 0;
    showToast(n === 1 ? "Discarded 1 change" : `Discarded ${n} changes`, "warning");
  }
  await refreshBuffer();
}

export function bindBuffer() {
  if (bindBuffer._bound) return;
  bindBuffer._bound = true;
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
}
