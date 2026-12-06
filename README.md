# Agent Notch

Agent Notch sits on the MacBook notch and shows what your local coding agents
are doing. Tool calls, file edits, and completions stay collapsed. Hover to
expand, or it opens itself when an agent needs a permission or an answer. No
Dock icon. No menu-bar extra.

Pre-1.0 public beta. The UI and provider hook mappings can still change before
1.0.

It talks to Codex, Claude Code, Grok, Gemini CLI, Antigravity, OpenCode, and
Cursor. Every integration runs the same tiny relay, which forwards the hook's
input to the app over a local socket.

## Install

Requirements: Apple Silicon Mac and macOS 14 or later.

### Unsigned beta

Start with the [Nightly Preview](https://github.com/Aforno/AgentNotch/releases/tag/nightly-preview).
Download `Agent-Notch-Nightly-macOS-arm64.dmg` and its matching `.sha256` file
into the same folder. In Terminal, change to that folder and verify the DMG:

```sh
shasum -a 256 -c Agent-Notch-Nightly-macOS-arm64.dmg.sha256
```

Continue only if it reports `OK`. Open the DMG, drag `Agent Notch.app` onto
the **Applications** shortcut, and launch it from Applications. Unsigned
previews have no Apple Developer ID and are not notarized by Apple. Check the
release notes for the signing status of the build you download.

If macOS blocks the preview, try opening it once, then go to **System Settings
→ Privacy & Security**, scroll to the blocked-app message, and click **Open
Anyway**. Confirm the prompt. See [Apple's instructions](https://support.apple.com/en-us/102445).

On first launch, connect a provider in Setup and follow any trust instructions.
There is no Dock icon or permanent menu-bar extra: hover over the notch to open
Activity Center or Settings. Displays without a hardware notch can use the
virtual notch.

Preview builds with in-app updates use **Settings → General → Updates**.
If your build shows **View Downloads**, download and verify the new DMG, quit
Agent Notch from Settings, then replace the app in `/Applications` and reopen
it. Your local history and preferences stay in place.

For a short first-use check and feedback instructions, see the
[beta tester guide](docs/BETA_TESTING.md).

### Homebrew and signed releases

This repository is a Homebrew tap. Install the current GitHub release with:

```sh
brew tap Aforno/agentnotch https://github.com/Aforno/AgentNotch
brew install --cask aforno/agentnotch/agent-notch
```

Homebrew 6 does not trust a third-party tap when you add it. The fully
qualified name trusts only this cask.

Later cask bumps land on `main` for signed releases. In signed packaged builds,
go to **Settings → General → Updates**. Choose **Check for Updates**, then
**Install** to download the update and relaunch. Turn on **Install automatically**
to download and install future updates as soon as an automatic check finds one.
Homebrew knows the app self-updates (`auto_updates true`). `brew upgrade --cask`
is still available if you prefer it.

For a manual signed install, download the DMG and matching `.sha256` file from the
[GitHub releases page](../../releases). Verify it before you open the app:

```sh
shasum -a 256 -c Agent-Notch-*-macOS-arm64.dmg.sha256
```

Open the DMG, drag `Agent Notch.app` onto the **Applications** shortcut, and
launch it from Applications.
Production releases are Developer ID signed and notarized. Unsigned previews
are marked as prereleases; follow the beta instructions above.

## Develop from source

Source builds need Swift 6.

```sh
./script/build_and_run.sh --verify
```

That builds both executables in debug, stages an ad-hoc signed
`dist/Agent Notch.app`, embeds the hook relay, launches the bundle, and checks
that the process and the private event socket stay up. The Codex desktop Run
action calls the same script.

On first launch, the setup window can install and test each provider observer.
After that, press Command-1 or use the notch to open Activity Center. Hover
until the notch fully expands to see the last three updated sessions.

## Provider integrations

Open Settings → Integrations and install Codex, Claude, Grok, Gemini,
Antigravity, OpenCode, Cursor, or any mix of them. Agent Notch:

1. copies its small relay to `~/.agentnotch/bin/agentnotch-hook`;
2. installs an observer-only hook or plugin through the provider's supported
   extension point, without replacing anything already there;
3. listens on `~/.agentnotch/agent.sock` with directory mode `0700` and socket
   mode `0600`. With Answer from the notch on, the same connection carries the
   answer back.

Config files:

- Codex: `~/.codex/hooks.json`
- Claude Code: `~/.claude/settings.json`
- Grok: `~/.grok/hooks/agentnotch.json`
- Gemini CLI: `~/.gemini/settings.json`
- Antigravity: `~/.gemini/config/hooks.json`
- Cursor: `~/.cursor/hooks.json`
- OpenCode: `~/.config/opencode/plugins/agentnotch.js`

In providers that have `/hooks`, that command shows the installed entries. Codex
also requires new command hooks to be trusted.

By default, provider hooks do not return decisions, inject context, or block
tools. Enabling Settings → Alerts & Privacy → Answer from the notch makes Codex
and Claude Code permission hooks wait up to 120 seconds for a supported answer.
Claude's `AskUserQuestion` and `ExitPlanMode` hooks also wait, but unrelated
`PreToolUse` events remain asynchronous observers. Grok, Gemini, Antigravity,
Cursor, and OpenCode remain display-only. If the app is unavailable or no answer
arrives, the provider shows its own prompt and Agent Notch still observes the wait.

They subscribe to each provider's documented session, prompt, tool, permission,
notification, and stop events. Claude Code observers use the documented
exec-form `args` array with asynchronous command handlers, so they cannot block
or control permission, elicitation, AskUserQuestion, or ExitPlanMode. Enabling
Answer from the notch adds synchronous handlers only for provider events the
notch can answer faithfully.

The relay accepts the snake_case payload used by Codex, Claude Code, Gemini CLI,
and Cursor, and Grok's camelCase payload. Antigravity uses camelCase
(`conversationId`, nested `toolCall`) and omits the event name on stdin; the
installed command passes `--event`. PreToolUse is not installed: Antigravity
treats `{}` as a deny. Stop writes `{"decision":"stop"}`. The OpenCode bridge
converts plugin events to that same observer payload.

The only transcript read is a fail-open, size-capped Codex approval bridge. Do
not add another parser.

If a tool never goes through a provider's local hook path, we cannot show it as
fine-grained activity.

Cursor's current hook API has no passive event for its native approval prompt.
Session, prompt, tool, failure, and completion activity still show. Cursor's own
approval dialog cannot wake the notch.

Grok sessions appear on their first agent-turn event. Grok also fires
`SessionStart` for lifecycle-only CLI calls such as version probes. Those are
ignored. No agent task has started.

- [Codex hooks documentation](https://learn.chatgpt.com/docs/hooks)
- [Codex configuration reference](https://learn.chatgpt.com/docs/config-file/config-reference)
- [Claude Code hooks reference](https://code.claude.com/docs/en/hooks)
- [Grok hooks reference](https://docs.x.ai/build/features/hooks)
- [Gemini CLI hooks reference](https://geminicli.com/docs/hooks/reference/)
- [Antigravity hooks reference](https://antigravity.google/docs/hooks)
- [OpenCode plugins reference](https://opencode.ai/docs/plugins/)
- [Cursor hooks reference](https://cursor.com/docs/hooks)

## Activity and attention

The notch stays collapsed for routine work. It auto-expands only when an agent
is waiting for a permission or an answer. Several waiting sessions form an
attention queue. Optional macOS notifications include an Open Session action.
Displays without a hardware notch can use the virtual notch or Activity Center.

Activity Center keeps local session history. Filter by provider or status,
search, and inspect plans, workflows, parent/child agents, recent files, and
event details. Open in Codex returns directly to the captured desktop thread.
Open session follows another provider's URL. Open app activates the captured
IDE, launching it when needed. Open terminal brings the source emulator
forward, and selects the tab in Terminal.app or iTerm2 when a TTY or session
id is present. If no app, session, or terminal destination exists, Agent Notch
reveals the working directory in Finder for non-Codex providers. Internal Codex
helpers do not expose an open action because they are not navigable threads.
Completed-history retention is in Settings.

## Local protocol

The relay sends the provider's raw hook input as one JSON line and prints what
the app answers. All event mapping, prompts, and decision JSON live in the app.
See [docs/PROTOCOL.md](docs/PROTOCOL.md).

## Architecture

- `AgentsNotchCore`: the wire format and Unix socket helpers that the app and
  the relay share.
- `AgentsNotchHook`: the relay that provider hooks run. It forwards stdin and
  prints the reply.
- `AgentsNotch`: the app. `HookServer` accepts relays. `HookMapper` turns
  payloads into events. `SessionStore` folds events into sessions.
  `HookInstaller` edits provider configs. The SwiftUI views render the store.

Hooks are push-only. The app may read provider-owned files for context on a
live hook, such as Codex thread titles and Grok workflows. It never invents
sessions from disk.

On launch, Agent Notch reconciles restored runners. It does not invent
completion. Dead or recycled origin process IDs complete immediately. Verified
waiting sessions stay waiting. Other actives enter a short `unknown`
(Reconnecting) grace period until a live hook arrives or the grace expires.

Session history stays on the machine. No analytics, no source upload, no remote
telemetry. If update checking is on, the app fetches the Sparkle appcast from
GitHub Releases at launch and once a day. Choosing Install or enabling automatic
installation lets the app fetch the release DMG. Sparkle validates the update
before replacing the app. Notifications are opt-in and delivered by macOS.

## Remove Agent Notch

Remove each installed provider integration from Settings → Integrations before
deleting the app. That deletes only Agent Notch hook entries. Other provider
config stays.

If you installed with Homebrew:

```sh
brew uninstall --cask aforno/agentnotch/agent-notch
```

After quitting, optional local history and the copied relay live in:

- `~/Library/Application Support/AgentNotch`
- `~/.agentnotch`

## Verification and releases

```sh
swift test
swift test -c release
./script/package_release.sh --adhoc
./script/check_repository.sh
```

The ad-hoc package checks release configuration and bundle structure and can
be shared as an explicitly labeled unsigned beta with its checksum. Maintainers
follow [`docs/RELEASING.md`](docs/RELEASING.md) for
Developer ID signing, notarization, stapling, checksums, Sparkle appcast
signing, and GitHub release automation.

## Security and contributing

Report vulnerabilities privately. See [`SECURITY.md`](SECURITY.md). Setup and
pull-request expectations are in [`CONTRIBUTING.md`](CONTRIBUTING.md). Provider
icon licensing and trademark notices are in
[`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md).

Agent Notch is available under the terms in [`LICENSE`](LICENSE).
