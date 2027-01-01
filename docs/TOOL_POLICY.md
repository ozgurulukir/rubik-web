# Web UI Tool-Exposure Policy

`rubik-web` embeds the `rubik` runtime in a multi-session Puma server. The CLI runtime assumes a single trusted
operator sitting at a TTY; the Web UI serves multiple concurrent browser sessions from one Ruby process. The tool
exposure policy is the boundary that keeps those two threat models separate.

Back to [Documentation Index](index.md) | [Design Document](DESIGN.md) | [API Reference](api.md)

## Default-Safe Enforcement

`Rubik::Web::ToolPolicy.apply!` runs immediately after `Rubik::Tools::Registry.build_default` in
`lib/rubik/web/session_boot.rb`. By default, each disabled tool is swapped with a fail-closed
`ToolPolicy::PolicyStub < Rubik::Tools::BaseTool`:

- The stub declares `REQUIRES = ["web_policy_disabled"]`, a coeffect no session ever provides. `Registry#schemas`
  therefore omits it from the LLM tool list, and its aliases are cleared by `Registry#swap`.
- `Registry#get` still resolves the canonical name to the stub. Calling `execute` raises
  `Rubik::Web::ToolPolicy::PolicyError` with the tool name, the reason, and the local opt-in instructions — an
  explicit actionable failure rather than a generic missing-tool error.
- The policy is enforced at the embed boundary only; no `rubik` internals are modified.

### Disabled Tools by Default

| Tool | Why excluded from Web sessions |
| :--- | :--- |
| `synthesize_tool` | Compiles and registers arbitrary Ruby tools into the live registry, escaping per-session isolation. |
| `synthesize_command` | Synthesizes REPL bang commands with arbitrary Ruby handlers, possibly persisted to project/global scope. |
| `unsynthesize` | Deletes synthesized commands/tools from the live registry and from project/global disk storage. |
| `provide_service` | Injects arbitrary services/coeffects into the root runtime context, bypassing session coeffect wiring. |
| `repair_runtime_service` | Mutates or synthesizes replacement runtime services (LSP, test runner, adapters) in isolated sub-contexts. |
| `exec_repl_command` | Gives the LLM indirect access to the full REPL command surface, including operator-only commands. |

## CLI-vs-Web Parity Boundary

The Web UI is intentionally **not** a full parity client for the `rubik` CLI. The following CLI surfaces are excluded
by construction, not merely hidden in the UI:

| Excluded surface | Rationale |
| :--- | :--- |
| Secrets / provider-key management (`SecretStore`, key set/delete commands) | Provider API keys must never enter browser requests, HTML, JSON, SSE payloads, or logs. Keys are configured out-of-band on the local machine. |
| `!connect`, `!model` provider/connection wizards | Interactive provider setup and credential flows belong to a trusted local TTY, not concurrent browser sessions. |
| `!allow-dir`, `!sandbox`, `!broker` | Operator-only security policy escalation; allowing a browser to widen command allowlists or sandbox grants would defeat the approval boundary. |
| `!allow-cmd` | **Available — intentional exception (see below).** Registered on the browser dispatch path, so it is *not* excluded; earlier revisions of this table listed it as excluded in error (issue #57). |
| Raw `!sh` | Unmediated shell execution; Web sessions use the guard-mediated `run_command` tool with `UI_APPROVAL` instead. |
| Arbitrary `Plugin::Manager` / `OverlayStorage` persistence | Loading or persisting Ruby plugins and overlays changes process-wide behavior shared by every session. |
| TTY-only commands (`!quit`, `!exit`, `!paste`, `!replay`, `!verbose`, `!verbosity`, `!goal`, `!plan`) | Require an interactive terminal; `HeadlessCommands` marks them `interactive: true` so `CommandRunner` returns `:unsupported`. |
| `UpdateChecker` and update/install flows | Background network checks and self-updates are a local operator concern. |
| Ambient globals (`Rubik.current_shell`, `Rubik.runtime_manager`, `Rubik.runtime`) | Never read or mutated; every session passes an explicit `Session::ShellFacade` and `Rubik::Runtime::Context` (`ctx.extend`). |
| The six runtime/synthesis tools above | Swapped with fail-closed `PolicyStub`s by `ToolPolicy.apply!`. |

See [docs/api.md](api.md#bang-commands) for the headless bang commands that *are* available in Web sessions.

### `!allow-cmd`: registered operator command, not an exclusion

`!allow-cmd` is deliberately **registered and live** on the browser dispatch path: `HeadlessCommands#register_commands!`
calls `Rubik::REPL::Commands::Workspace::ApprovalCommands.register_allow_cmd_command(@registry)`
(`lib/rubik/web/headless_commands.rb:82`), and the headless context is built with `agent_caller: false`
(`headless_commands.rb:28-35`), so the upstream agent-caller veto does not fire for browser-originated input dispatched
through `SessionBangCommands` (`lib/rubik/web/session_bang_commands.rb`). In practice `!allow-cmd list|add|remove`
token-prefix entries are scoped to the session (project scope is an explicit opt-in flag), token-prefix matching is
guard-mediated, and broad single-token dangerous prefixes are rejected — see `test/test_bang_commands.rb`
(`test_allow_cmd_lists_adds_and_removes_session_command_prefixes`,
`test_allow_cmd_rejects_broad_single_token_dangerous_commands`,
`test_allow_cmd_rejects_global_scope_over_browser_dispatch`) and `test/test_auto_apply_sync.rb`
(`test_allow_cmd_with_project_scope_works_without_scoped_error`). This row previously claimed `!allow-cmd` was excluded
(inherited from the issue-#23 exclusion survey); that contradicted the registration, so the table now documents the
actual behavior (issue #57). If a future hardening pass decides browser sessions must not widen allowlists at all, the
removal point is the single registration at `headless_commands.rb:82` plus the `allow-cmd` entry in
`test/test_bang_commands.rb`'s registered-names list — file that as a separate behavior-change issue; do not silently
re-list `!allow-cmd` as excluded here.

#### `--global` scope is rejected in browser sessions

`HeadlessCommands#guard_allow_cmd_global_scope!` wraps the registered `allow-cmd` handler and screens the parsed scope
via `Rubik::REPL::Commands::Base.parse_scope` before the upstream handler ever runs. Any `--global` / `-g` scope flag
(leading or trailing, including NBSP-padded spellings) is refused with an explicit message and **no config mutation or
disk persistence**. A stray `--global` / `--global=...` token in any other argument position (e.g.
`!allow-cmd add --global "cmd"`) is refused as well, so browser input never records it as a session/project entry.
This closes the cross-session escalation where one browser session could persist to the shared global config
(`~/.rubik/config.yml` → `security.command_allowlist`) and widen approvals inherited by every session in the process
(issue #84). Session scope (the default) and `--project` (explicit local opt-in, confined to the workspace's
`.rubik/config.yml`) remain available. Upstream vetoes for broad single-token dangerous commands and catastrophic
patterns still apply to all non-global commands; the upstream agent-caller veto applies only to agent-invoked paths
(`agent_caller: true`) and is never exercised here because the headless context sets `agent_caller: false`.
`--global=true` is also refused defensively although upstream does not treat it as a scope flag.

## Local Opt-In

Runtime synthesis and REPL mutation can be enabled **only** through local server configuration, never through an HTTP
request, a prompt, or a `Rubik::Config` value fetched from a workspace file:

```bash
bundle exec bin/rubik-web --root /path/to/workspace --allow-unsafe-tools
```

Or programmatically:

```ruby
server = Rubik::Web::Server.new(root: "/path/to/workspace", allow_unsafe_tools: true)
# Also accepted by Rubik::Web::SessionManager.new and Rubik::Web::Session.new.
```

Opting in exposes all six tools to every session served by that process and breaks the per-session isolation
guarantee. Use it only on a trusted single-user loopback instance. `allow_unsafe_tools` is strictly boolean: any
other value fails closed.

## Upstream Contract Tracking

- [rubik-web#22](https://github.com/ozgurulukir/rubik-web/issues/22) tracked
  [rubik#1293](https://github.com/ozgurulukir/rubik/issues/1293) (fixed by
  [rubik#1297](https://github.com/ozgurulukir/rubik/pull/1297) in `rubik 0.26.0`): `BaseTool.requires` now resolves
  inherited `REQUIRES`, so the four LSP tools are omitted when `LSP_MANAGER` is absent and stay visible when it is
  provided. Both cases are enforced in `test/test_tool_policy.rb`.
