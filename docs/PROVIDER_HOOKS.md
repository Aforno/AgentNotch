# Provider hooks

Provider hooks are passive observers by default: they do not make permission
decisions, block tools, or inject context. The relay ignores `SIGPIPE`, forwards
stdin to the app, prints the reply (or passive response), and exits `0` even
when Agent Notch is not running.

## Answer from the notch

When **Answer from the notch** is enabled:

- **Codex** and **Claude Code** permission and elicitation hooks switch to
  `--answer` with a 120-second timeout. Claude Code also adds synchronous
  `PreToolUse` matchers only for `AskUserQuestion` and `ExitPlanMode`; all other
  tools remain 5-second asynchronous observers.
- **OpenCode** waits for a decision on V2 `permission.evaluate` events whose
  effect is `ask`. V1 uses `permission.ask` and `output.status`. If no answer
  arrives, the original permission decision stands.
- **Grok Build**, **Gemini CLI**, and **Antigravity** remain display-only.

If the app is unavailable or no decision arrives before timeout, the hook writes
its passive response (see [PROTOCOL.md](PROTOCOL.md#passive-responses)) and the
provider shows its own prompt. Keep passive stdout rules in sync with
`HookRequest.passiveResponse` and its tests.

## Mapping and provider notes

`HookPayload` decodes both snake_case and camelCase payloads and known aliases
(`conversation_id`, date formats). `HookEventName` is the single event alias
table, and `HookMapper.map` is the single mapper.

- **Codex**: Maps plan and workflow tools. Resolves titles from the last 8 MiB
  of `session_index.jsonl`. An explicit `PermissionRequest` reviewer wins.
  Otherwise, the app uses the matching turn's reviewer cached during
  `PreToolUse` or searches backward through the transcript in chunks.
  Missing or unknown reviewers keep the request visible. `Interrupt` settles
  user interrupts. Codex has no `StopCancelled` or `StopFailure`.
- **Claude Code**: Uses exec-form `command`/`args` and async empty-stdout
  handlers by default. Ignores `idle_prompt` (a delayed ping after `Stop`).
  On startup, existing installations gain a passive
  [`Interrupt` hook](https://code.claude.com/docs/en/hooks#interrupt) for
  Claude Code 2.1.335 and later. Agent Notch checks the launcher and npm
  package metadata without running Claude. If the version is unknown, it
  only adds the handler when an `Interrupt` group already exists.
  Interrupts from any source mark the turn
  as **Stopped**, release pending approvals, and skip completion alerts.
  When Claude supplies `prompt_id`, a delayed interrupt cannot end a newer
  prompt. Claude skips this hook on exit and when Ctrl+Enter sends queued
  messages.
- **Grok Build** has one integration for the [Agents Window](https://docs.grok.com/build/agents-window/hooks)
  and [Terminal UI](https://docs.grok.com/build/features/hooks). Install writes
  both hook files. On startup, Agent Notch detects its own hooks in either
  file and adds any missing hooks to both. Custom hooks and existing
  conversation IDs are preserved. Removing the integration disables both.
  - The Terminal UI appears on its first agent turn (ignoring lifecycle-only
    `SessionStart` probes), strips `<user_query>` wrappers, resolves title and
    subagent hierarchy from its session tree, and skips duplicate Claude and desktop
    compatibility hooks when the native terminal hook is installed. Settles turns on
    `Stop`, `StopFailure`, `StopCancelled`, and `idle_prompt` (as a backstop that
    never overwrites an observed terminal state). Retains `promptId` so a delayed
    turn-end for an older prompt cannot settle a newer turn, while unseen prompt
    IDs still settle.
  - The Agents Window reports prompts, tools, subagents, failures, and
    completion. It still uses the `.cursor` directory and the relay label
    `cursor`. Interactive sessions appear on the first prompt. Headless
    `agent -p` runs can appear at session start. Agent Notch tracks the agent
    process past shell wrappers so closing a terminal can settle a session
    even when no `sessionEnd` arrives.
- **Antigravity** uses a named `agentnotch` entry in the app, IDE, and CLI’s shared
  [hooks file](https://antigravity.google/docs/hooks/). Setup detects the
  `config`, `antigravity`, `antigravity-ide`, or `antigravity-cli` directory under `~/.gemini`.
  - `SessionStart` opens the conversation. The first `PreInvocation` starts
    the turn and supplies its title from `lastUserInput`. Further model calls
    show thinking without restarting the timer. The relay passes `--event`
    for older payloads that omit `hookEventName` and for offline replies.
  - `PostToolUse` observes all tools with the `.*` matcher. Successful
    `write_file` and `edit_file` calls use `toolCall.args.Path`. Older
    `write_to_file` and `replace_file_content` calls still work. Agent Notch
    skips the `PreToolUse` permission gate and replies to `Stop` with
    `{"decision":"stop"}`.
- **Gemini CLI (legacy)** stays independent during Google's
  [transition to Antigravity](https://antigravity.google/docs/cli/gcli-migration/).
  Setup looks for `~/.gemini/settings.json`. Existing `gemini-cli:` session IDs,
  `Before`/`After` lifecycle hooks, and status notifications continue to work.
- **OpenCode**: The generated plugin writes hook frames directly to the Unix
  socket. It orders writes per session and lets later events through while a
  permission request waits for an answer. One [dual-version plugin](https://opencode.ai/docs/build/plugins/migrate-v1)
  supports V2 and V1 starting at 1.18.29. Agent Notch refreshes the managed
  plugin on startup. Restart OpenCode to load the update. V2 tracks delivered
  prompts, execution outcomes, session forms, tool calls, and permission replies.
  Queuing a follow-up leaves the current approval available.

All disk reads for enrichment live in `ProviderContext` (titles, hierarchy,
workflows, and the Codex reviewer lookup). They never invent a live
session.

## Format drift and fixtures

If an observed provider sends an unknown event name or undecodable JSON,
**Settings → Integrations** flags that provider row with a **Copy payload**
button (stored in memory only). A clean decode of the same event clears a decode
error; reinstalling or removing the provider clears either report.

Real scrubbed payloads live under
`Tests/AgentsNotchTests/Fixtures/<provider>/<version>/<event>.json` and are
verified by `ProviderFixtureTests`. When a provider changes its format, add a
new version directory rather than overwriting an older one.

## Config paths

| Provider | Configuration |
| --- | --- |
| Codex | `~/.codex/hooks.json` |
| Claude Code | `~/.claude/settings.json` |
| Grok Build | `~/.cursor/hooks.json` and `~/.grok/hooks/agentnotch.json` |
| Antigravity | `~/.gemini/config/hooks.json` |
| Gemini CLI (legacy) | `~/.gemini/settings.json` |
| OpenCode | `~/.config/opencode/plugins/agentnotch.js` |

Installers must only add or remove Agent Notch entries, preserve unrelated
settings, symlink targets, and file modes, and stay idempotent.
