// Subagent detail pane rendering.

import { els } from "./context.js";
import { formatJson, relativeTime, formatDuration, formatClockTime } from "./util.js";
import { renderMarkdown } from "./markdown.js";
import { SUBAGENT_EVENT_LABELS, classifySubagentState, subagentBadgeClass } from "./subagents.js";

export function appendSubagentSection(parent, title) {
  const section = document.createElement("section");
  section.className = "subagent-section";
  const heading = document.createElement("h3");
  heading.className = "subagent-section-title";
  heading.textContent = title;
  section.appendChild(heading);
  parent.appendChild(section);
  return section;
}

export function appendMetaRow(parent, label, value, extraClass) {
  if (value === undefined || value === null || value === "") return;
  const row = document.createElement("div");
  row.className = "subagent-meta-row";
  const labelEl = document.createElement("span");
  labelEl.className = "subagent-meta-label";
  labelEl.textContent = label;
  const valueEl = document.createElement("span");
  valueEl.className = `subagent-meta-value${extraClass ? ` ${extraClass}` : ""}`;
  valueEl.textContent = String(value);
  row.appendChild(labelEl);
  row.appendChild(valueEl);
  parent.appendChild(row);
}

function renderSubagentEmpty(detail) {
  detail.innerHTML = `
    <div class="diff-empty">
      <div class="diff-empty-icon" aria-hidden="true">
        <svg width="22" height="22" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"><path d="M16 21v-2a4 4 0 0 0-4-4H6a4 4 0 0 0-4 4v2"/><circle cx="9" cy="7" r="4"/><path d="M22 21v-2a4 4 0 0 0-3-3.87"/><path d="M16 3.13a4 4 0 0 1 0 7.75"/></svg>
      </div>
      <div class="diff-empty-title">No subagents yet</div>
      <div class="diff-empty-sub">When Rubik delegates a task, you'll follow its progress here — live, from the moment it starts.</div>
    </div>
  `;
}

function appendSubagentHeader(detail, group) {
  const header = document.createElement("div");
  header.className = "subagent-detail-header";
  const titleWrap = document.createElement("div");
  titleWrap.className = "subagent-detail-titlewrap";
  const titleEl = document.createElement("h3");
  titleEl.className = "subagent-detail-title";
  titleEl.textContent = group.label;
  const idEl = document.createElement("div");
  idEl.className = "subagent-detail-id";
  idEl.textContent = group.id;
  titleWrap.appendChild(titleEl);
  titleWrap.appendChild(idEl);
  const badgeEl = document.createElement("span");
  badgeEl.className = `badge ${subagentBadgeClass(group.kind)}`;
  badgeEl.textContent = group.stateLabel;
  header.appendChild(titleWrap);
  header.appendChild(badgeEl);
  detail.appendChild(header);
}

function appendSubagentMeta(detail, group, live) {
  const meta = document.createElement("div");
  meta.className = "subagent-meta";
  if (live.started_at) {
    appendMetaRow(meta, "Started", `${relativeTime(live.started_at)} · ${formatClockTime(live.started_at)}`);
  }
  if (live.uptime_seconds !== undefined && live.uptime_seconds !== null) {
    const label = group.kind === "done" || group.kind === "error" ? "Ran for" : "Running for";
    appendMetaRow(meta, label, formatDuration(live.uptime_seconds));
  }
  if (live.current_step !== undefined && live.current_step !== null && live.max_steps) {
    appendMetaRow(meta, "Steps", `${live.current_step} of ${live.max_steps}`);
  } else if (live.max_steps) {
    appendMetaRow(meta, "Step budget", String(live.max_steps));
  }
  if (live.grants_received) {
    appendMetaRow(meta, "Budget grants", String(live.grants_received));
  }
  if (live.run) {
    appendMetaRow(meta, "Run", String(live.run));
  }
  if (meta.children.length > 0) detail.appendChild(meta);
}

function appendSubagentPromptSection(detail, group, live) {
  if (!live.prompt) return;
  const section = appendSubagentSection(detail, "Task");
  const promptText = String(live.prompt);
  if (promptText.length > 500) {
    const preview = document.createElement("p");
    preview.className = "subagent-prompt";
    preview.textContent = promptText.slice(0, 500);
    section.appendChild(preview);
    const wrap = document.createElement("details");
    wrap.className = "subagent-flow-details";
    const summary = document.createElement("summary");
    summary.textContent = "Show full task";
    const full = document.createElement("p");
    full.className = "subagent-prompt";
    full.textContent = promptText;
    wrap.appendChild(summary);
    wrap.appendChild(full);
    section.appendChild(wrap);
  } else {
    const para = document.createElement("p");
    para.className = "subagent-prompt";
    para.textContent = promptText;
    section.appendChild(para);
  }
  appendMetaRow(section, "Type", live.type || "");
  appendMetaRow(section, "Model", live.model || "");
  if (live.parent_id && String(live.parent_id) !== group.id) {
    appendMetaRow(section, "Parent", String(live.parent_id));
  }
}

function appendSubagentLiveStatusSection(detail, live) {
  const section = appendSubagentSection(detail, "Live status");
  const operation = live.operation;
  let operationText = "";
  if (typeof operation === "string") {
    operationText = operation;
  } else if (operation && typeof operation === "object") {
    operationText = String(operation.name || operation.tool || operation.action || JSON.stringify(operation)).slice(0, 120);
  }
  appendMetaRow(section, "Now", operationText);
  if (live.last_progress_seconds_ago !== undefined && live.last_progress_seconds_ago !== null) {
    const ago = Math.round(Number(live.last_progress_seconds_ago));
    appendMetaRow(section, "Last activity", Number.isNaN(ago) ? "" : ago < 2 ? "just now" : `${ago}s ago`);
  }
  appendMetaRow(section, "Note", live.state_note || "");
  appendMetaRow(section, "Error", live.last_error || "", "is-error-text");
}

function appendSubagentResultSection(detail, live) {
  const resultText = live.result ? String(live.result) : live.result_summary ? String(live.result_summary) : "";
  if (resultText) {
    const section = appendSubagentSection(detail, "Result");
    const body = document.createElement("div");
    body.className = "subagent-result message-body";
    body.innerHTML = renderMarkdown(resultText.slice(0, 12000));
    section.appendChild(body);
  }
  if (live.result_ref || live.transcript_ref) {
    const refs = document.createElement("div");
    refs.className = "subagent-refs";
    [live.result_ref, live.transcript_ref].filter(Boolean).forEach((ref) => {
      const chip = document.createElement("span");
      chip.className = "subagent-ref-chip";
      chip.textContent = String(ref);
      refs.appendChild(chip);
    });
    detail.appendChild(refs);
  }
}

function appendSubagentFlowSection(detail, events) {
  if (events.length === 0) return;
  const section = appendSubagentSection(detail, "Context flow");
  const list = document.createElement("ol");
  list.className = "subagent-flow";
  events.forEach((entry) => {
    const item = document.createElement("li");
    item.className = "subagent-flow-item";

    const timeEl = document.createElement("span");
    timeEl.className = "subagent-flow-time";
    timeEl.textContent = formatClockTime(entry.timestamp);
    item.appendChild(timeEl);

    const kindEl = document.createElement("span");
    kindEl.className = `badge ${subagentBadgeClass(classifySubagentState(entry.status))}`;
    kindEl.textContent = SUBAGENT_EVENT_LABELS[entry.event] || entry.event || "Event";
    item.appendChild(kindEl);

    if (entry.summary) {
      const summaryEl = document.createElement("span");
      summaryEl.className = "subagent-flow-summary";
      summaryEl.textContent = entry.summary;
      item.appendChild(summaryEl);
    }

    if (entry.payload && Object.keys(entry.payload).length > 0) {
      const wrap = document.createElement("details");
      wrap.className = "subagent-flow-details";
      const summary = document.createElement("summary");
      summary.textContent = "Details";
      const pre = document.createElement("pre");
      pre.className = "tool-pre";
      pre.textContent = formatJson(entry.payload);
      wrap.appendChild(summary);
      wrap.appendChild(pre);
      item.appendChild(wrap);
    }

    list.appendChild(item);
  });
  section.appendChild(list);
}

export function renderSubagentDetail(group) {
  const detail = els.subagentDetail;
  if (!detail) return;
  const wasNearBottom = detail.scrollHeight - detail.scrollTop - detail.clientHeight < 80;
  const prevScrollTop = detail.scrollTop;
  const openDetailIndexes = Array.from(detail.querySelectorAll("details"))
    .map((el, idx) => (el.open ? idx : -1))
    .filter((idx) => idx >= 0);
  detail.innerHTML = "";

  if (!group) {
    renderSubagentEmpty(detail);
    return;
  }

  const live = group.live || {};
  appendSubagentHeader(detail, group);
  appendSubagentMeta(detail, group, live);
  appendSubagentPromptSection(detail, group, live);
  if (group.live) appendSubagentLiveStatusSection(detail, live);
  appendSubagentResultSection(detail, live);
  appendSubagentFlowSection(detail, group.events);

  if (openDetailIndexes.length > 0) {
    const allDetails = detail.querySelectorAll("details");
    openDetailIndexes.forEach((idx) => {
      if (allDetails[idx]) allDetails[idx].open = true;
    });
  }
  detail.scrollTop = wasNearBottom ? detail.scrollHeight : prevScrollTop;
}
