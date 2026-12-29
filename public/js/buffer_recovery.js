// Snapshot recovery (undo / rollback) and per-session auto-apply opt-in.

import { els, state, getActiveSessionId } from "./context.js";
import { apiPost } from "./api.js";
import { showToast } from "./toast.js";
import { refreshBuffer } from "./buffer.js";

function bufferBase() {
  return `/sessions/${encodeURIComponent(getActiveSessionId())}/buffer`;
}

export async function refreshSnapshots() {
  try {
    const res = await fetch(`${bufferBase()}/snapshots`);
    if (!res.ok) return;
    const data = await res.json();
    const list = Array.isArray(data.snapshots) ? data.snapshots : [];
    state.snapshots = list;
    if (!els.bufferSnapshotSelect) return;

    const previous = els.bufferSnapshotSelect.value;
    els.bufferSnapshotSelect.innerHTML = "";
    if (list.length === 0) {
      const option = document.createElement("option");
      option.value = "";
      option.textContent = "No snapshots";
      els.bufferSnapshotSelect.appendChild(option);
    } else {
      list.slice().reverse().forEach((snap) => {
        const option = document.createElement("option");
        option.value = String(snap.id);
        const time = snap.created_at ? new Date(snap.created_at * 1000).toLocaleTimeString() : "";
        option.textContent = `${snap.id} · ${snap.file_count || 0} file(s)${time ? ` · ${time}` : ""}`;
        els.bufferSnapshotSelect.appendChild(option);
      });
      if (list.some((snap) => snap.id === previous)) els.bufferSnapshotSelect.value = previous;
    }

    const disabled = list.length === 0 || state.busy;
    els.bufferSnapshotSelect.disabled = disabled;
    if (els.btnBufferUndo) els.btnBufferUndo.disabled = disabled;
    if (els.btnBufferRollback) els.btnBufferRollback.disabled = disabled || !els.bufferSnapshotSelect.value;
  } catch (_err) {
    // Ignore transient network errors; the next refresh retries.
  }
}

export async function refreshAutoApply() {
  try {
    const res = await fetch(`${bufferBase()}/auto_apply`);
    if (!res.ok) return;
    const data = await res.json();
    if (els.bufferAutoApply && data.mode) els.bufferAutoApply.value = data.mode;
  } catch (_err) {
    // Ignore transient network errors.
  }
}

export async function undoBuffer() {
  const res = await apiPost(`${bufferBase()}/undo`, {});
  if (!res.ok) {
    showToast(res.data.error || "Failed to undo snapshot", "error");
  } else {
    showToast(res.data.restored ? "Restored previous snapshot" : "No snapshots to undo", res.data.restored ? "success" : "warning");
  }
  await Promise.all([refreshBuffer(), refreshSnapshots()]);
}

export async function rollbackBuffer() {
  const snapshotId = els.bufferSnapshotSelect ? els.bufferSnapshotSelect.value : "";
  if (!snapshotId) return;
  const res = await apiPost(`${bufferBase()}/rollback`, { snapshot_id: snapshotId });
  if (!res.ok) {
    showToast(res.data.error || "Failed to rollback snapshot", "error");
  } else {
    showToast(res.data.restored ? `Rolled back to ${snapshotId}` : "Snapshot not found", res.data.restored ? "success" : "error");
  }
  await Promise.all([refreshBuffer(), refreshSnapshots()]);
}

export async function setAutoApplyMode(mode) {
  const res = await apiPost(`${bufferBase()}/auto_apply`, { mode });
  if (!res.ok) {
    showToast(res.data.error || "Failed to update auto-apply policy", "error");
    await refreshAutoApply();
    return;
  }
  showToast(mode === "manual" ? "Auto-apply set to manual" : `Auto-apply set to ${mode}`, "success");
}

export function bindBufferRecovery() {
  if (bindBufferRecovery._bound) return;
  bindBufferRecovery._bound = true;
  if (els.btnBufferUndo) els.btnBufferUndo.addEventListener("click", () => undoBuffer());
  if (els.btnBufferRollback) els.btnBufferRollback.addEventListener("click", () => rollbackBuffer());
  if (els.bufferSnapshotSelect) {
    els.bufferSnapshotSelect.addEventListener("change", () => {
      if (els.btnBufferRollback) els.btnBufferRollback.disabled = !els.bufferSnapshotSelect.value || state.busy;
    });
  }
  if (els.bufferAutoApply) {
    els.bufferAutoApply.addEventListener("change", () => setAutoApplyMode(els.bufferAutoApply.value));
  }
  refreshSnapshots();
  refreshAutoApply();
}
