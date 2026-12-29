// Read-only status panels: session background tasks and kernel dmesg lines.

import { els, state, sessionId } from "./context.js";

function statusClass(status) {
  const s = String(status || "").toLowerCase();
  if (s === "running") return "is-running";
  if (s === "killed") return "is-error";
  if (["done", "completed", "exited"].includes(s)) return "is-done";
  return "is-muted";
}

function levelClass(level) {
  const l = String(level || "").toLowerCase();
  if (["err", "crit", "alert", "emerg"].includes(l)) return "is-error";
  if (["warn", "notice"].includes(l)) return "is-warn";
  return "is-muted";
}

function renderEmpty(container, text) {
  container.innerHTML = "";
  const empty = document.createElement("div");
  empty.className = "status-empty";
  empty.textContent = text;
  container.appendChild(empty);
}

export function renderTasks() {
  if (!els.tasksList) return;
  const tasks = Array.isArray(state.tasks) ? state.tasks : [];
  const running = tasks.filter((task) => task.status === "running").length;
  const doneCount = tasks.filter((task) =>
    ["done", "completed", "exited"].includes(String(task.status || "").toLowerCase())
  ).length;

  if (els.tasksSummary) {
    els.tasksSummary.textContent = tasks.length === 0
      ? "No background tasks"
      : `${running} running · ${tasks.length} total`;
  }
  [els.tasksTabCount, els.statusToggleCount].filter(Boolean).forEach((badge) => {
    badge.textContent = String(tasks.length);
    badge.classList.toggle("hidden", tasks.length === 0);
    badge.classList.toggle("is-running", running > 0);
    badge.classList.toggle("is-done", tasks.length > 0 && running === 0 && doneCount === tasks.length);
  });
  if (els.btnToggleStatus) els.btnToggleStatus.classList.toggle("has-changes", running > 0);

  els.tasksList.innerHTML = "";
  if (tasks.length === 0) {
    renderEmpty(els.tasksList, "No background tasks in this session.");
    return;
  }

  tasks.forEach((task) => {
    const row = document.createElement("div");
    row.className = "status-row";

    const head = document.createElement("div");
    head.className = "status-row-head";
    const dot = document.createElement("span");
    dot.className = `status-dot ${statusClass(task.status)}`;
    dot.setAttribute("aria-hidden", "true");
    const idEl = document.createElement("span");
    idEl.className = "status-row-id";
    idEl.textContent = String(task.id || "task");
    const stateEl = document.createElement("span");
    stateEl.className = `status-badge ${statusClass(task.status)}`;
    stateEl.textContent = String(task.status || "unknown").toUpperCase();
    head.append(dot, idEl, stateEl);

    const cmd = document.createElement("div");
    cmd.className = "status-row-command";
    cmd.textContent = String(task.command || "");
    cmd.title = cmd.textContent;

    const meta = document.createElement("div");
    meta.className = "status-row-meta";
    const exitPart = task.exit_code === null || task.exit_code === undefined ? "" : ` · exit ${task.exit_code}`;
    meta.textContent = `PID ${task.pid ?? "—"} · uptime ${Number(task.uptime_seconds || 0).toFixed(1)}s${exitPart}`;

    row.append(head, cmd, meta);
    const logs = Array.isArray(task.logs) ? task.logs : [];
    if (logs.length > 0) {
      const pre = document.createElement("pre");
      pre.className = "status-row-logs";
      pre.textContent = logs.join("\n");
      row.appendChild(pre);
    }
    els.tasksList.appendChild(row);
  });
}

export function renderDmesg() {
  if (!els.dmesgList) return;
  const entries = Array.isArray(state.dmesg) ? state.dmesg : [];

  if (els.dmesgSummary) {
    els.dmesgSummary.textContent = entries.length === 0 ? "No diagnostics yet" : `${entries.length} recent lines`;
  }
  els.dmesgList.innerHTML = "";
  if (entries.length === 0) {
    renderEmpty(els.dmesgList, "No kernel diagnostics recorded yet.");
    return;
  }

  entries.forEach((entry) => {
    const row = document.createElement("div");
    row.className = "status-log-line";
    const level = document.createElement("span");
    level.className = `status-log-level ${levelClass(entry.level)}`;
    level.textContent = String(entry.level || "info").toUpperCase();
    const sub = document.createElement("span");
    sub.className = "status-log-subsystem";
    sub.textContent = `[${entry.subsystem || "kernel"}]`;
    const msg = document.createElement("span");
    msg.className = "status-log-message";
    msg.textContent = String(entry.message || "");
    row.append(level, sub, msg);
    els.dmesgList.appendChild(row);
  });
}

async function fetchStatus(path, seqKey, abortKey, assign) {
  if (!els.tasksList || !els.dmesgList) return;
  const seq = ++state[seqKey];
  if (state[abortKey]) state[abortKey].abort();
  const controller = typeof AbortController === "function" ? new AbortController() : null;
  state[abortKey] = controller;
  try {
    const res = await fetch(path, controller ? { signal: controller.signal } : undefined);
    if (seq !== state[seqKey] || !res.ok) return;
    const data = await res.json();
    if (seq !== state[seqKey]) return;
    assign(data);
  } catch (_err) {
    // Ignore transient network errors and aborted superseded requests.
  } finally {
    if (state[abortKey] === controller) state[abortKey] = null;
  }
}

export function refreshTasks() {
  return fetchStatus(
    `/sessions/${encodeURIComponent(sessionId)}/tasks`,
    "tasksRequestSeq", "tasksAbort",
    (data) => { state.tasks = Array.isArray(data.tasks) ? data.tasks : []; renderTasks(); }
  );
}

export function refreshDmesg() {
  return fetchStatus(
    `/sessions/${encodeURIComponent(sessionId)}/dmesg`,
    "dmesgRequestSeq", "dmesgAbort",
    (data) => { state.dmesg = Array.isArray(data.entries) ? data.entries : []; renderDmesg(); }
  );
}

export function refreshStatusPanels() {
  refreshTasks();
  refreshDmesg();
}
