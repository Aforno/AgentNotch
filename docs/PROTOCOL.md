# Local protocol

Provider hooks invoke the bundled relay (`~/.agentnotch/bin/agentnotch-hook`).
The relay is intentionally dumb: it forwards stdin to the app and prints the
app's reply. All event mapping, prompts, and decision formatting live in the
app.

## Transport

The app listens on an `AF_UNIX` stream socket at `~/.agentnotch/agent.sock`
(directory `0700`, socket `0600`). A second app instance refuses to bind while a
live listener answers.

Each hook invocation opens one connection:

1. The relay writes one newline-terminated `HookRequest` JSON line and keeps the
   connection open.
2. The app writes the exact bytes the relay should print to stdout and closes
   the connection.
3. The relay prints those bytes—or the provider's passive response if the app is
   unreachable, silent, or returns nothing—and exits `0`.

```json
{
  "provider": "claude-code",
  "event": null,
  "answer": true,
  "parentPID": 12345,
  "environment": { "TERM_PROGRAM": "Apple_Terminal", "TTY": "/dev/ttys001" },
  "payload": "<base64 of the provider's raw stdin>"
}
```

- `provider` / `event`: from `--provider` and `--event` (`event` is used when a
  provider omits the event name from stdin).
- `answer`: from `--answer`; allows the app to hold the connection for a user
  decision.
- `parentPID` / `environment`: used to locate the originating app or terminal.
  Forwarded keys are defined in `HookRequest.environmentKeys`, including
  `AGENTS_NOTCH_APPLICATION_URL` (HTTPS links on the provider's own domains).
- `payload`: capped at 1 MiB. Larger inputs are drained and answered passively.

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
| Claude Code | *(empty)* |
| Antigravity `Stop` | `{"decision":"stop"}\n` |
| All others | `{}\n` |

## Sessions

`HookMapper` maps payloads to `AgentEvent` values. Session IDs use
`provider:nativeId` (with `:agentId` appended for subagents). `AgentSession.apply`
folds events tolerating out-of-order delivery. History is persisted to
`~/Library/Application Support/AgentNotch/sessions-v2.json`.

This protocol is internal to the app and its bundled relay; third-party senders
are not supported. At launch, the app refreshes installed integrations and
updates the copied relay if its contents changed.
