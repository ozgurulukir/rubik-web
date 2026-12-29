---
title: "Usage & Workflows"
order: 2
category: "Guides"
description: "Work in the three-pane workspace: stream turns, review and apply staged diffs, resolve approvals, switch models and follow subagents."
---

# Usage & Workflows

## The three-pane workspace

| Pane | What it provides |
| :--- | :--- |
| **Left sidebar** | Brand header, **New conversation**, workspace badge, conversation history, staged buffer file shortcuts, contextual subagent activity |
| **Center stream** | 740px reading measure with streamed Markdown (`marked` + `highlight.js`), collapsible tool-call cards, inline approval cards, composer with model/role picker, read-only **Plan** toggle and Send/Stop controls |
| **Right drawer** | `diff2html` viewer for staged edits (Unified / Split), per-file **Apply** / **Discard**, **Apply All** / **Discard** and baseline conflict resolution |

## Streaming turns

Submitting a prompt creates a turn on the active workspace session. Only one turn runs at a time per session; an
overlapping submission receives `409 Conflict`. While the turn runs, the UI receives JSON SSE frames:

- assistant text chunks (`chunk`, `chunk_end`, `turn_completed`)
- tool invocations and their results (`tool_call`, `tool_result`)
- provider retry notices and errors (`llm_retry`, `turn_error`)
- buffer updates (`buffer_updated`)
- approval and subagent events

Tool cards expand to show arguments, status and output. Sensitive keys (API keys, tokens, secrets) are redacted before
serialization by `PayloadSanitizer`.

## Reviewing and applying staged edits

Agent file edits do **not** touch disk automatically:

1. Edits stage in `Rubik::Buffer::Manager` with `Rubik::Buffer::SnapshotStore` attached for crash durability.
2. `GET /sessions/:id/buffer` returns the dirty file list, `diff_all` unified diff and line stats with a strong
   SHA-256 `ETag`; unchanged refreshes return `304 Not Modified` instead of re-transferring the diff.
3. Inspect changes in Unified or Split view, then click **Apply** on individual files or **Apply All**.
4. If the baseline file changed on disk since staging, a conflict prompt offers an explicit forced overwrite scoped to
   the affected paths, or cancel.
5. **Discard** drops staged edits without modifying disk.
6. **Undo / Rollback** restores a previous `SnapshotStore` checkpoint, and the **Auto-apply** selector lets you opt into
   per-session `on_test`, `on_finish`, or `always` modes (default `manual`, in-memory only).
7. **Quality actions** (**Test**, **Lint**, **Format**) run allowlisted workspace checks and stream sanitized output
   over SSE; lint checks staged content via a temp copy and format stages Ruby edits in memory so unapplied files never
   write to disk unexpectedly.

> The virtual buffer gates staged file edits. It is **not** an OS sandbox for arbitrary shell commands.

![rubik-web staged diff review drawer with diff2html](../../assets/screenshots/rubik-web-diff.png)

## Async goal mode

Toggle **Goal** in the composer (mutually exclusive with **Plan**) to run `Rubik::Orchestrator::Loop#run(..., goal_mode: true)`
on a dedicated worker thread (`POST /sessions/:id/goals`). A live progress banner tracks steps, budget, and ledger
revisions over SSE and provides a **Stop goal** button (`POST /sessions/:id/goals/cancel`).

## Tasks & diagnostics panels

The review drawer includes read-only **Tasks** (`GET /sessions/:id/tasks`) and **Diagnostics** (`GET /sessions/:id/dmesg`)
tabs alongside Changes and Subagents so you can inspect background task logs and kernel diagnostics without leaving
the workspace.

## Turn control and inline approvals

- **Cancel:** press `Esc` or click **Stop** to request cooperative cancellation of the active turn (`POST /sessions/:id/cancel`).
  The runtime loop observes the cancellation token between steps, streaming chunks and tool dispatches.
- **Approvals:** when a tool or security guard asks for confirmation, an inline card lets you **Approve** or **Deny**
  (`GET` / `POST /sessions/:id/approvals/:approval_id`). `ask_user` prompts are answered the same way, so no TTY stdin
  is required. Timeouts and cancellations fail closed.

## Sessions, transcripts and models

- **New conversation** posts to `/sessions/:id/partials/sessions/new`, activates an isolated `Runtime::Context` child
  (`ctx.extend`), and redirects to `/sessions/:id`.
- Sessions and workspaces are addressable via `/sessions/:id` and `/workspaces/:workspace_id/sessions/:id`. Switching
  replaces the single `#sse-bridge` `hx-sse:connect` stream cleanly so only one SSE connection stays open per tab.
- The sidebar lists active and persisted historical sessions; transcripts render as ERB partials with post-swap
  `marked` / `highlight.js` highlighting and can be resumed (`POST /sessions/:id/resume` or partial action) or deleted.
- The composer submits prompts, cancellations, and model switches via `hx-post` while preserving accessible combobox
  keyboard navigation (`aria-activedescendant`, `Home` / `End`). JSON endpoints (`/models`, `/model`, `/turns`,
  `/cancel`, `/transcript`) remain available for programmatic callers.

## Live subagent panel

The review drawer includes a **Subagents** tab with a live running count. Each delegated helper shows its task, status,
result and a chronological context-flow timeline fed by `Rubik::EventBus` events (`unit_state_changed`,
`subagent_completed`, `subagent_error_paused`, `subagent_budget_exhausted`, `subagent_context_compacted`,
`subagent_auto_apply_failed`, `subagent_question`, `subagent_message_to_parent`).

Notices also reach the maestro: mid-turn they are enqueued into the running loop; while idle, a wake-worthy notice
starts an autonomous turn. Disable this with `subagents.reactive_wakeup: false` in your Rubik configuration.

## Keyboard shortcuts & accessibility

| Shortcut | Action |
| :--- | :--- |
| `Ctrl+Enter` / `Cmd+Enter` | Send the composer prompt |
| `Esc` | Cancel an active turn or dismiss banners |

The UI provides a skip link to the conversation, `aria-live` status regions, `:focus-visible` outlines, a persistent
Dark / Light theme toggle and `36–44px` touch targets on coarse pointers.

## Programmatic check

```bash
curl -H 'X-CSRF-Token: <token>' \
     -H 'Content-Type: application/json' \
     -d '{"prompt":"Summarize this workspace"}' \
     http://127.0.0.1:4567/sessions/<id>/turns
```

See the [HTTP & SSE API Reference](../api/) for headers, CSRF tokens and the full endpoint list.
