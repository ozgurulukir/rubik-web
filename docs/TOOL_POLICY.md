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
| `!allow-cmd`, `!allow-dir`, `!sandbox`, `!broker` | Operator-only security policy escalation; allowing a browser to widen command allowlists or sandbox grants would defeat the approval boundary. |
| Raw `!sh` | Unmediated shell execution; Web sessions use the guard-mediated `run_command` tool with `UI_APPROVAL` instead. |
| Arbitrary `Plugin::Manager` / `OverlayStorage` persistence | Loading or persisting Ruby plugins and overlays changes process-wide behavior shared by every session. |
| TTY-only commands (`!quit`, `!exit`, `!paste`, `!replay`, `!verbose`, `!verbosity`, `!goal`, `!plan`) | Require an interactive terminal; `HeadlessCommands` marks them `interactive: true` so `CommandRunner` returns `:unsupported`. |
| `UpdateChecker` and update/install flows | Background network checks and self-updates are a local operator concern. |
| Ambient globals (`Rubik.current_shell`, `Rubik.runtime_manager`, `Rubik.runtime`) | Never read or mutated; every session passes an explicit `Session::ShellFacade` and `Rubik::Runtime::Context` (`ctx.extend`). |
| The six runtime/synthesis tools above | Swapped with fail-closed `PolicyStub`s by `ToolPolicy.apply!`. |

See [docs/api.md](api.md#bang-commands) for the headless bang commands that *are* available in Web sessions.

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
