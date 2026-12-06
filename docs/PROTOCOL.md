# Local protocol

Provider hooks run the bundled relay, `~/.agentnotch/bin/agentnotch-hook`. The
relay is deliberately dumb: it forwards the provider's stdin to the app and
prints whatever the app answers. All provider knowledge (event mapping, prompts,
decision JSON) lives in the app, so a relay never needs updating for a mapping
change.

## Transport

One `AF_UNIX` stream socket at `~/.agentnotch/agent.sock`. The directory mode is
`0700` and the socket mode is `0600`, so only the same macOS user can connect.
A second app instance refuses to bind while a live listener answers.

Each hook invocation is one connection:

1. The relay connects and writes one JSON line, a `HookRequest`, terminated by
   `\n`. It keeps the connection open.
2. The app writes the exact bytes the relay must print to the provider, then
   closes the connection.
3. The relay prints them, or the provider's passive response when the app is
   unreachable, silent, or answers with nothing, and exits 0.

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

- `provider` and `event` come from the relay's `--provider` and `--event`
  flags. `event` names the hook when a provider's payload does not.
- `answer` is `--answer`: the app may hold the connection until the user
  decides.
- `parentPID` and `environment` let the app find the terminal or app that
  launched the agent. The relay forwards the keys in
  `HookRequest.environmentKeys`, including `AGENTS_NOTCH_APPLICATION_URL`.
  The app accepts HTTPS conversation links on the provider’s own domains.
- `payload` is at most 1 MiB. For larger inputs the relay drains stdin and
  returns the provider’s passive response.

## Answers

When `answer` is set, the provider can take a decision (Codex and Claude Code),
the event waits for the user, and Answer from the notch is on, the app holds
the connection instead of answering at once. The notch shows the prompt. A
click writes the provider's decision JSON (`hookSpecificOutput`) and closes the
connection.

If the relay hangs up first, the app drops the prompt. The relay gives up after
110 seconds, 10 seconds inside Claude Code's 120-second hook budget, and prints
the passive response so the provider shows its own prompt. Turning on Privacy
mode or disabling Answer from the notch releases held hooks immediately.

## Passive responses

What a relay prints when the app has nothing to say
(`HookRequest.passiveResponse`):

| Provider | Output |
| --- | --- |
| Claude Code | empty |
| Antigravity `Stop` | `{"decision":"stop"}` and a newline |
| Everything else | `{}` and a newline |

## Sessions

The app maps each payload to an `AgentEvent` (`HookMapper`). Session IDs are
`provider:nativeId`, and subagents append `:agentId`. Events from the same
session fold into one `AgentSession` (`AgentSession.apply`). The fold tolerates
the out-of-order delivery that concurrent hooks produce. History is stored in
`~/Library/Application Support/AgentNotch/sessions-v2.json`.

The protocol is internal between the app and its own relay. Both ship in the
same bundle. At launch the app refreshes the installed integrations and copies
the bundled relay if its contents have changed. Third-party tools are not a supported sender.
