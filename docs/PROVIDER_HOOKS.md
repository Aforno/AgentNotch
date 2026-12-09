# Provider hooks

Provider hooks are passive observers by default. They do not make permission
decisions, block tools, or inject context. The relay ignores `SIGPIPE`, forwards
stdin to the app, prints the app's reply or the provider's passive response,
and exits 0 even if Agent Notch is not running.

Enabling Answer from the notch adds `--answer` and a 120-second timeout to
Codex and Claude Code permission and elicitation handlers, and switches
OpenCode's `permission.ask` bridge to wait for a decision and apply
`output.status`. Claude Code also gets narrow synchronous `PreToolUse`
matchers for `AskUserQuestion` and `ExitPlanMode`; other tools keep a 5-second
asynchronous observer. The app holds the relay's connection while the prompt is
open. A notch click writes the provider decision JSON. If the app is
unavailable or no answer arrives, the hook writes the passive response and the
provider shows its own prompt. Claude permission handlers become synchronous
only while this setting is enabled. Grok, Gemini, Antigravity, and Cursor do
not wait for a decision. Gemini's Notification hook only reports status.
Antigravity does not install PreToolUse: that hook requires `decision`
(`allow`/`deny`/`ask`) and `{}` denies the tool. Stop writes
`{"decision":"stop"}` so the turn can end. Cursor has no approval hook.

Passive stdout is provider-specific. Claude Code receives empty stdout.
Antigravity Stop writes `{"decision":"stop"}`. The other integrated providers
receive `{}` followed by a newline. Keep this in sync with
`HookRequest.passiveResponse` and its tests.

## Compatibility and enrichment

- `HookPayload` accepts snake_case and camelCase provider payloads,
  supported aliases such as `conversation_id`, and the tested date formats.
- `HookEventName` is the only event alias table. `HookMapper.map` is the
  single event mapper: one switch, with provider quirks as inline cases.
- Codex maps plan and workflow tools, resolves titles from the last 8 MiB of
  `session_index.jsonl`, and reads the transcript's last 8 MiB for the reviewer
  only when a permission payload omits `approvals_reviewer`.
  Missing reviewer context leaves the request visible. Remove that
  bridge when Codex supplies the reviewer directly. `Interrupt` settles a user
  interrupt. Codex has no `StopCancelled` or `StopFailure` event.
- Grok becomes visible on its first agent turn, strips `<user_query>` wrappers,
  resolves missing title/hierarchy from its session tree, and skips duplicate
  Claude/Cursor compatibility hooks when the native Grok relay is installed.
  Turn settlement listens for `Stop`, `StopFailure`, `StopCancelled`, and Grok's
  `idle_prompt` notification so a truncated stream or usage limit cannot leave
  the spinner running. Grok `promptId` values are retained on hook events so a
  delayed turn-end report for a known older prompt cannot settle a newer turn.
  An unseen prompt id still settles, covering interrupted bash-mode work.
  `idle_prompt` is only a backstop: it does not replace a terminal outcome that
  Agent Notch already observed. Claude's `idle_prompt` is a delayed idle ping
  after Stop and is ignored.
- Claude Code uses exec-form `command`/`args` and asynchronous empty-stdout
  handlers for permission and elicitation events. Enabling Answer from the
  notch adds `--answer` handlers only for supported interactive events.
- Cursor exposes session, prompt, tool, failure, and completion hooks. It has
  no passive native approval hook, so it cannot raise notch attention for
  approval. Interactive sessions become visible on their first prompt:
  `sessionStart` fires when the CLI or a composer opens, and closing the
  terminal skips `sessionEnd`. Headless `agent -p` runs fire only
  `sessionStart` and `sessionEnd`, so the app reads the agent's argv and
  keeps a `--print` start visible. Cursor runs hooks through `$SHELL -c`; the
  app records the agent process past that wrapper, and the app settles
  terminal-hosted Cursor sessions once that process exits (closed terminal
  mid-turn). A `SessionEnd` for a session the app never saw is dropped.
- Gemini CLI Before/After lifecycle aliases map to the same protocol event
  types.
- Antigravity uses a named `agentnotch` hook in `~/.gemini/config/hooks.json`.
  Payloads are camelCase (`conversationId`, `workspacePaths`, nested
  `toolCall`) and omit the event name; the installed command passes `--event`.
  PreInvocation 0 becomes SessionStart. PostToolUse matchers use `.*` (`*` is
  not valid regex). Do not install PreToolUse: it is a permission gate.
- OpenCode's generated plugin converts its events to hook payloads first.

Disk walks stay in `ProviderContext`. Provider-owned reads are limited to
title, hierarchy, and workflow resolution and the bounded Codex approval bridge
above. They must never invent a live session.

## Format drift

Providers change their hook formats without notice. When a hook arrives from an
observed provider with an event name Agent Notch does not know, or with JSON it
cannot decode, Settings → Integrations shows the problem on that provider's row
with a Copy payload action. The payload stays in memory only. A clean read of
the same event clears an undecodable-payload report; installing or removing the
provider clears either kind.

`Tests/AgentsNotchTests/Fixtures/<provider>/<version>/<event>.json` holds real
captured payloads, scrubbed of paths and emails. Every fixture must stay
readable, and `ProviderFixtureTests` pins what the important ones map to. When a
provider changes its format, add a folder for the new version instead of
editing an old one.

## Observer configuration

| Provider | Configuration |
| --- | --- |
| Codex | `~/.codex/hooks.json` |
| Claude Code | `~/.claude/settings.json` |
| Grok | `~/.grok/hooks/agentnotch.json` |
| Gemini CLI | `~/.gemini/settings.json` |
| Antigravity | `~/.gemini/config/hooks.json` |
| Cursor | `~/.cursor/hooks.json` |
| OpenCode | `~/.config/opencode/plugins/agentnotch.js` |

Install and uninstall only this app's entries. Preserve unrelated entries,
symlink targets, and file modes. Repeated operations must be idempotent.
