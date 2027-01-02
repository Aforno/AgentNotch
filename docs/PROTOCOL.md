# Local protocol

Provider hooks invoke the bundled relay (`~/.agentnotch/bin/agentnotch-hook`).
The relay forwards stdin to the app and prints its reply. The OpenCode plugin
sends the same frames directly from Bun. The app maps events, displays prompts
and formats decisions.

## Transport

The app listens on an `AF_UNIX` stream socket at `~/.agentnotch/agent.sock`
(directory `0700`, socket `0600`). A second app instance refuses to bind while a
live listener answers.

Each hook opens one connection. In v2, the request starts with byte `0x02`,
followed by two unsigned 32-bit big-endian lengths. The first is the size of
the UTF-8 JSON header (up to 64 KiB), the second is the size of the raw payload
(up to 1 MiB). The header and payload follow immediately, without a delimiter.

An example request header is shown below.

```json
{
  "provider": "claude-code",
  "event": null,
  "answer": true,
  "parentPID": 12345,
  "environment": { "TERM_PROGRAM": "Apple_Terminal", "TTY": "/dev/ttys001" }
}
```

- `provider` / `event`: from `--provider` and `--event` (`event` is used when a
  provider omits the event name from stdin).
- `answer`: from `--answer`; allows the app to hold the connection for a user
  decision.
- `parentPID` / `environment`: used to locate the originating app or terminal.
  Forwarded keys are defined in `HookRequest.environmentKeys`, including
  `AGENTS_NOTCH_APPLICATION_URL` (HTTPS links on the provider's own domains).

The listener also accepts older newline-terminated JSON requests with a
base64-encoded `payload` field. The relay drains oversized input and returns
the provider's passive response.

The sender keeps the connection open until the app writes its reply and
closes. The relay prints the reply and exits `0`, falling back to the passive
response if the app is unavailable. Passive replies can precede event mapping.
The app applies hooks in arrival order, including requests that need a user
decision.

The **Test** button in Settings sends the reserved event `AgentNotchRelayTest`
with empty stdin. The app replies with `{"agentNotch":"ok"}` and a newline.
This distinguishes a live listener from the relay's offline fallback without
recording a provider event or changing the connection status.

## Answers

When `answer` is true, the provider supports answers (Codex, Claude Code, or
OpenCode), the event is waiting on the user, and **Answer from the notch** is
enabled, the app holds the connection open and shows the prompt. Clicking an
action writes the provider's decision JSON and closes the connection.

If the relay disconnects first, the app dismisses the prompt. The relay times
out after 110 seconds (10 seconds inside the 120-second hook budget) and prints
the passive response so the provider falls back to its own prompt. Enabling
Privacy mode or disabling Answer from the notch releases held connections
immediately. When a turn ends or a new turn supersedes a request, the app
returns the provider's passive response on the retired connection.

## Passive responses

Printed when the app has no decision to return (`HookRequest.passiveResponse`):

| Provider | Stdout |
| --- | --- |
| Claude Code, Grok Build Agents Window (`cursor`) | *(empty)* |
| Antigravity `Stop` | `{"decision":"stop"}\n` |
| All others | `{}\n` |

## Sessions

`HookMapper` maps payloads to `AgentEvent` values. Session IDs use
`provider:nativeId` (with `:agentId` appended for subagents). Grok Build keeps
the `cursor:` prefix for desktop sessions and `grok:` for terminal sessions to
preserve existing history. `AgentSession.apply`
folds events using provider timestamps when available. The app accepts hooks
while loading history and replays them against the restored sessions.

History lives in `~/Library/Application Support/AgentNotch/sessions-v3.sqlite`.
The app imports `sessions-v2.json` once. It keeps the original data in an
intermediate file until the rows and migration marker commit together.
Interrupted imports resume on launch. Changed sessions and deletions are
saved in transactions, with an immediate flush on completion, deletion or quit.

This protocol is internal to the app and its bundled relay; third-party senders
are not supported. At launch, the app refreshes installed integrations and
updates the copied relay if its contents changed.
