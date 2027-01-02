# Agent Notch

Agent Notch sits in the MacBook notch and shows what your local coding agents
are doing. Routine tool calls, file edits, and completions stay collapsed; hover
to expand, or let it open when an agent needs a permission or an answer. No Dock
icon or menu-bar extra.

Pre-1.0 public beta. The UI and provider hook mappings may still change.

Agent Notch supports Codex, Claude Code, Grok Build, Antigravity, and OpenCode.
Gemini CLI remains available as a legacy integration.

## Install

Requires an Apple Silicon Mac running macOS 14 or later.

### Nightly preview (unsigned beta)

Download `Agent-Notch-Nightly-macOS-arm64.dmg` and its `.sha256` file from the
[Nightly Preview](https://github.com/Aforno/AgentNotch/releases/tag/nightly-preview)
release into the same folder, verify the checksum, and drag `Agent Notch.app` to
Applications:

```sh
shasum -a 256 -c Agent-Notch-Nightly-macOS-arm64.dmg.sha256
```

Unsigned previews are not Developer ID signed or notarized. If macOS blocks
launch, open it once, then go to **System Settings → Privacy & Security** and
click **Open Anyway** ([Apple's instructions](https://support.apple.com/en-us/102445)).

On first launch, connect a provider in Setup. Hover over the notch (or the
virtual notch on displays without a hardware notch) to open Activity Center or
Settings. For testing notes and bug reports, see
[docs/BETA_TESTING.md](docs/BETA_TESTING.md).

### Homebrew and signed releases

```sh
brew tap Aforno/agentnotch https://github.com/Aforno/AgentNotch
brew install --cask aforno/agentnotch/agent-notch
```

Manual signed DMGs and `.sha256` checksums are on the
[GitHub releases page](../../releases). Production releases are Developer ID
signed and notarized.

In-app updates live under **Settings → General → Updates** (Homebrew is marked
`auto_updates true`). If an unsigned preview shows **View Downloads** instead of
**Check for Updates**, quit the app and replace it in `/Applications` manually;
your history and preferences stay intact.

## Provider integrations

Install any combination of providers from **Settings → Integrations**. Agent
Notch copies its relay binary to `~/.agentnotch/bin/agentnotch-hook`, adds
non-destructive entries to each provider's config, and listens on a private Unix
socket at `~/.agentnotch/agent.sock` (`0700` dir, `0600` socket).

| Provider | Config path | Upstream docs |
| --- | --- | --- |
| Codex | `~/.codex/hooks.json` | [Codex hooks](https://learn.chatgpt.com/docs/hooks) · [Config](https://learn.chatgpt.com/docs/config-file/config-reference) |
| Claude Code | `~/.claude/settings.json` | [Claude Code hooks](https://code.claude.com/docs/en/hooks) |
| Grok Build | `~/.cursor/hooks.json` and `~/.grok/hooks/agentnotch.json` | [Agents Window](https://docs.grok.com/build/agents-window/hooks) · [Terminal UI](https://docs.grok.com/build/features/hooks) |
| Antigravity | `~/.gemini/config/hooks.json` | [Antigravity hooks](https://antigravity.google/docs/hooks/) |
| Gemini CLI (legacy) | `~/.gemini/settings.json` | [Gemini CLI hooks](https://geminicli.com/docs/hooks/reference/) |
| OpenCode | `~/.config/opencode/plugins/agentnotch.js` | [OpenCode plugins](https://opencode.ai/docs/plugins/) |

By default, every hook is a passive observer: it never blocks tools, injects
context, or returns decisions. Turning on **Settings → Alerts & Privacy → Answer
from the notch** lets Codex, Claude Code, and OpenCode hooks wait for a decision
from the notch, Activity Center, or a macOS notification. If no answer arrives
(or the app is closed), the hook falls back to the provider's own prompt. Grok Build,
Antigravity, and Gemini CLI remain display-only.

If you're [moving from Gemini CLI](https://antigravity.google/docs/cli/gcli-migration/),
install **Antigravity** in Integrations and restart the Antigravity app or CLI.
Your Gemini CLI hooks and session history stay in place. You can remove the
legacy integration separately.

See [docs/PROVIDER_HOOKS.md](docs/PROVIDER_HOOKS.md) for per-provider behavior
and quirks, and [docs/PROTOCOL.md](docs/PROTOCOL.md) for the local relay wire
format.

## Activity and privacy

- **Notch & Activity Center**: Hover the notch to see the three most recently
  updated sessions, or press `⌘1` to open Activity Center for full history,
  filtering, search, plans, subagents, recent files, and jump-back links to your
  IDE, terminal (Terminal.app, iTerm2, tmux, WezTerm, Kitty), or Finder.
- **Local only**: Session history stays on your Mac. No analytics, telemetry, or
  source upload. The only network traffic is Sparkle checking GitHub Releases
  for updates when update checks are enabled.

## Develop from source

Requires Swift 6 on Apple Silicon (macOS 14+).

```sh
./script/build_and_run.sh --verify
```

This builds in debug, stages an ad-hoc signed `dist/Agent Notch.app` with the
embedded relay, launches it, and checks that the app and socket stay up.

Before opening a PR, run:

```sh
swift test
swift test -c release
./script/package_release.sh --adhoc
./script/check_repository.sh
```

### Layout

- `AgentsNotchCore`: wire format and Unix socket helpers shared by app and relay.
- `AgentsNotchHook`: relay binary invoked by provider hooks; forwards stdin and
  prints the app's reply.
- `AgentsNotch`: the macOS app (`HookServer`, `HookMapper`, `SessionStore`,
  `HookInstaller`, and SwiftUI views).

Further docs: [CONTRIBUTING.md](CONTRIBUTING.md),
[docs/UI_GUIDELINES.md](docs/UI_GUIDELINES.md),
[docs/RELEASING.md](docs/RELEASING.md).

## Uninstall

Remove installed provider integrations in **Settings → Integrations** before
deleting the app so only Agent Notch's hook entries are cleaned up. If installed
via Homebrew:

```sh
brew uninstall --cask aforno/agentnotch/agent-notch
```

Optional local data lives in `~/Library/Application Support/AgentNotch` and
`~/.agentnotch`.

## Security and license

Report vulnerabilities privately per [SECURITY.md](SECURITY.md). Third-party
licenses and provider icon attributions are in
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md). Licensed under
[LICENSE](LICENSE).
