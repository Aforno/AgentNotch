# Changelog

All notable changes to Agent Notch will be documented in this file. The format
follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and releases
use [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.5.0] - 2027-01-02

### Added

- Hover over Install in Settings to read the changelog for an available
  update. Move the pointer into the preview to scroll through longer notes.

### Changed

- Grok and Cursor now appear together as Grok Build. Existing installations
  automatically gain both Agents Window and Terminal UI hooks on startup.
  Sessions and custom hooks are preserved.
- Passive hooks return sooner, and OpenCode sends events directly to Agent
  Notch. The notch uses less animation and pointer tracking when idle.
- Activity Center caches search results. Session history moves to a local
  SQLite database on first launch so updates only write changed sessions.
- Antigravity now tracks native session starts and current file edits. Setup
  detects it separately from Gemini CLI, which remains available as a legacy
  integration with its existing hooks and history.

### Fixed

- Approval buttons fit short prompts, and pinned details show the command,
  plan, or full question before you answer. Passive alerts no longer hide
  requests you can answer.
- Notification actions and keyboard shortcuts apply only to the request you
  saw. Ending a turn or its parent releases outstanding hooks immediately.
- Cancelling a turn in Claude Code 2.1.335 or later clears pending approvals
  and shows **Stopped** without a completion alert.
- Reopening the app clears stale approval prompts. Closing a session preserves
  its result and finish time. Long-task alerts measure the current turn.
- Activity Center shows matching subagents, respects collapsed search results,
  and limits navigation and Delete to the focused list. Live durations update
  while you wait. Relative file links open in the agent's working directory.
- The notch dismisses on clicks in other Agent Notch windows and follows the
  pointer over those windows. Settings reports global shortcut conflicts.
- The integration test now requires a reply from the running app and leaves
  the last real provider event unchanged.

## [0.4.1] - 2026-12-11

### Added

- Unsigned preview builds now include their own Stable (`stable-preview`) vs.
  Nightly (`nightly-preview`) release channel toggle in Settings → General →
  Updates.

### Fixed

- Fixed the notch panel failing to install its SwiftUI view on launch in 0.4.0.

## [0.4.0] - 2026-12-10

### Added

- Answer OpenCode prompts from the notch or Activity Center, and allow or deny
  supported permission requests directly from macOS notifications.
- Activity Center shows how long sessions spent working and waiting, and can
  copy session summaries as Markdown. Settings offers retention from 3 days
  through Forever.
- Return to the originating tmux, WezTerm, or Kitty pane, and open files directly
  from the notch.
- Hide the notch in fullscreen, toggle it with a global shortcut, and opt into
  notifications when tasks that ran for at least a minute finish.
- Onboarding detects installed providers and offers to set them up together.
  Settings → Integrations can test the hook relay, and
  `script/simulate_notch.sh` can replay hook fixtures.
- Settings → Integrations shows when a provider sends a hook Agent Notch cannot
  read, usually a sign that the provider changed its hook format. Copy payload
  puts it on the clipboard for a bug report.

### Changed

- Nightly and release builds use macOS 26 runners, so shipped apps link
  against the macOS 26 SDK.

- The hook relay is now a dumb pipe. It forwards the provider's stdin over one
  socket (`agent.sock`) and prints the app's reply. Answers use the same
  connection, and the separate `reply.sock` is gone. Hook mapping now lives
  only in the app.
- The codebase is about a third of its previous size. The models, store,
  installer, updater, and UI are rewritten around discriminated unions:
  `PromptKind`, `ReplyDecision`, `UpdateState`, and `OpenDestination`.
- Session history moves to `sessions-v2.json`. Earlier history is not migrated.
- Unsigned previews can be signed with a fixed self-signed certificate, so
  macOS keeps privacy permissions across in-app updates.
- The nightly workflow removes the stale `nightly` release that only offered
  legacy ZIP builds while previews publish to `nightly-preview`.

### Fixed

- The notch keeps its expanded state when it moves between displays.
- Settings menus sit at the trailing edge again, tabs keep their size when
  selected, and disabled rows fade.
- Failure notifications stay off until attention notifications are on, so
  macOS is asked for permission before either is delivered.
- Activity Center answers arrow keys, Return, and Delete again after a row is
  clicked.
- Settings and Activity Center open in front of the current app and keep
  their saved size and position from earlier releases.
- Notch text and icons stay light when macOS is in light mode.

### Removed

- The debug event simulator and gallery.
- Third-party `AgentEvent` senders. The socket now accepts only the bundled
  relay's format.

## [0.3.2] - 2026-11-25

### Added

- Signed builds can automatically install updates and relaunch when users enable
  Install automatically in Settings → General.

### Changed

- Release and nightly downloads use a DMG with a drag-to-Applications shortcut.
- Installing an available update takes one click in Settings.

## [0.3.1] - 2026-11-25

### Fixed

- Agent Notch no longer crashes at startup when macOS returns notification
  permission settings on a background queue.

## [0.3.0] - 2026-11-24

### Added

- The notch briefly shows "Claude finished · repo" (or failed) when a
  top-level agent ends. Click it to open the session.
- A soft orange glow runs around the notch when a new prompt arrives.
- Settings → Integrations shows each observer's status, including when its
  last event arrived.
- Debug builds have a Notch Gallery (Settings → Debug) that renders every
  notch presentation side by side.
- Settings → General has an Update channel picker. Nightly checks the signed
  appcast that the nightly workflow now publishes to the rolling `nightly`
  release. Stable stays the default.
- Observer-only Google Antigravity integration. Install writes a named
  `agentnotch` hook to `~/.gemini/config/hooks.json` and maps PreInvocation,
  PostToolUse, and Stop. PreToolUse is omitted because a missing `decision`
  denies the tool. Stop writes `{"decision":"stop"}`. PostToolUse matches
  `.*` because `*` is not valid regex.

### Changed

- Switching between Stable and Nightly discards the previous channel's update
  offer and checks the selected feed once, even with automatic checks off. If
  the installed build is ahead of Stable, Settings says when the next update
  arrives. Manual-update previews open the selected channel's download page.
- Unsigned betas show manual update instructions and View Downloads in Settings
  instead of starting Sparkle or offering automatic checks and update channels.
  Unsigned prereleases no longer change the Homebrew cask. Installation docs,
  release notes, and a beta tester guide explain checksums and Gatekeeper.
- The expanded notch no longer draws an outline.
- Active state and primary actions use a signature azure instead of system
  blue and the system accent colour.
- Settings → General is grouped into Notch, System, and Updates, with
  shorter descriptions.
- Activity Center rows and headers use compact ages ("4m") instead of
  second-by-second relative times, and rows no longer repeat the provider name.
- UI colours and type sizes come only from the shared style tokens.
  `script/check_repository.sh` rejects raw values.
- Activity Center, thread detail, and notifications no longer show raw
  titles such as `[Image #1]`, `<user_query>`, or "Untitled task"; they fall
  back to the project name, as the notch list already did.
- With Privacy mode on, the empty notch list still shows which agent last
  finished and in which project, and the waiting pill no longer repeats the
  provider name when a session has no project.
- The Privacy mode description now says notifications hide the project too.
- Codex hooks no longer decode every record in the 4 MiB tail of
  `session_index.jsonl` or the session transcript. The relay searches raw bytes
  for the session ID or `turn_context` first. The title lookup drops from about
  60 ms to 2 ms, and the approval lookup from 17 ms to 2 ms.

- Hover feedback now covers Settings, Setup, and the custom dropdown: pill and
  icon buttons, pane tabs, filter chips, group disclosure, and menu options all
  answer the pointer, and menu options track the pointer as well as the arrow
  keys.
- The empty notch list separates its state from the action it offers, so "No
  active agents" and "Browse recent" no longer read as one sentence.
- Thread detail measures its own chrome instead of assuming fixed heights, and
  shares one scroll-fade implementation with the reply surface.

### Fixed

- Codex Auto mode now stays quiet when a long turn pushes its automatic
  approval setting beyond the last 4 MiB of the transcript.
- Approval prompts retain full multiline commands and plans. Question options
  preserve their original labels so selecting a long answer does not send a denial.
- Concurrent tool activity no longer hides an unanswered notch approval.
- Delayed completion and failure events from an older turn no longer settle a
  newer turn or its child agents.
- Privacy mode hides activity text and fallback task titles in the reply header.
- Release verification accepts compiled icon catalogs as well as raw SwiftPM assets.
- The Codex approval lookup no longer drops the first transcript record when
  the 4 MiB tail starts exactly at a record boundary, and no longer reads past
  the tail limit when Codex appends mid-read. A dropped `turn_context` could
  show an automatic-reviewer approval as needing user input.
- Installs now sweep hook events AgentNotch no longer observes. Claude Code
  settings kept a `StopCancelled` entry written by an older release even though
  the event no longer exists; monitoring repairs it on launch and leaves hooks
  other tools own untouched.
- Grok turns that end without Stop (usage limit, output limit, interrupt, or
  max-turns) no longer leave the spinner running. StopCancelled and Grok's
  idle_prompt settle the turn; StopFailure shows a readable error. Codex
  Interrupt settles a user interrupt. Claude idle_prompt is not treated as
  attention.
- Answering a permission prompt from the notch now retires that prompt
  immediately instead of waiting for the hook's disconnect to reach socket
  reconciliation, so the resolved prompt cannot linger on screen.
- Long permission prompts no longer hide their own Allow and Deny buttons. The
  notch reply surface scrolls once it passes its maximum height, with the same
  faded bottom edge the thread detail already used.
- Setup no longer pushes Finish off-window when several integrations report
  trust instructions or install errors. The provider list scrolls, the finish
  actions stay pinned, and the window resizes with its content.
- The custom Settings dropdown now flips above its control near the bottom of a
  display and clamps to the visible frame instead of running off screen.
- Disabled Settings rows dim once, to the next rung of the text ladder, rather
  than compounding two opacities into unreadable grey.
- The Activity Center relative timestamp moved up to the 10pt floor the type
  scale documents.

## [0.2.1] - 2026-09-03

### Added

- Multi-monitor physical notch display preference ("Display with notch") to pin
  the notch surface to the built-in MacBook screen even when an external display
  is set as primary.
- In-app updates download and install from GitHub Releases. Check, Download,
  then Restart to Update, matching the two-step flow from T3 Code. Homebrew
  marks the cask as self-updating.
- Recovery menu-bar item when the notch surface is unavailable, with Activity
  Center, Settings, Setup, and Quit.
- Terminal origin identification for Alacritty, Hyper, and Tabby terminals.
- Structured logging across the hook relay, sockets, runtime, and
  notifications.
- Settings and onboarding banner when a hook sends an unsupported protocol
  version, so a stale relay after upgrade is visible.

### Changed

- Consolidated session index projection (`SessionIndex`) into a shared,
  `Sendable` graph traversal consumed directly by Activity Center, eliminating
  redundant hierarchy and cycle resolution.
- Provider integration install and uninstall actions now run asynchronously on
  background utility tasks with UI maintenance disabling.
- Pointer display tracking throttles mouse move events with dispatch work item
  cancellation to prevent high-polling mice from waking the main run loop.
- Waiting reply prompt height observation uses SwiftUI `PreferenceKey` to
  eliminate body evaluation state mutations.
- Concurrency primitives in `AnswerModeAvailability` modernized from `NSLock`
  to `OSAllocatedUnfairLock`.
- Update checks use the Sparkle appcast instead of opening the GitHub releases
  page. Automatic checks default on, run at launch and once a day, and never
  download or install until you ask.
- Setup and Integrations list each provider with install or remove. Follow-up
  instructions and errors stay under the name. Setup finishes as Finish Setup
  when an observer is installed, or Finish without Connecting otherwise.
- Activity Center's Active and Attention metrics filter the session list. Its
  status filters now keep completed and failed sessions separate.
- Tool lifecycle events with a shared call identifier render as one timeline
  entry, even when another important event arrives between them.
- Notch controls show hover and press. Waiting-prompt shortcuts activate after
  a click and remain active only while the pointer is over the prompt.
- Primary actions pick black or white text from the system accent so light
  yellow, green, and orange fills stay readable.

### Fixed

- A repeated app launch now opens Activity Center in the existing process and
  exits before competing for the local event socket. Two overlapping launches
  no longer both quit: only a strictly older process is treated as the owner,
  and an exclusive lock breaks remaining ties.
- Activity Center's Active and Attention counts follow the current provider,
  project, date, and search filters, so clicking a chip matches the number it
  shows.
- Activity Center project headings no longer expose the decorative folder as
  an unrelated VoiceOver action, and long session titles show in hover help.
- Privacy mode no longer leaks working-directory names into notification
  subtitles. Failure notifications withdraw when sessions resolve.
- Launch no longer crashes when no screen is attached (clamshell / no
  display).
- Failed event-socket binds retry with backoff instead of staying down.
- Persistence cleanup stops throwing when unlinking nonexistent sockets.
- Notch panel frame stays strictly under AppKit control during layout
  transitions.
- Swift 6 builds no longer warn about notification logging or the hook relay
  test's trailing closure.
- Retry after a Sparkle startup failure starts the updater again instead of
  doing nothing until relaunch.
- An ineligible update (newer macOS required, and similar Sparkle reasons) no
  longer shows as "Up to date".
- Check for Updates from the app menu opens Settings → General so the result
  is visible.
- Completed sessions can remain in Activity Center for three or seven days,
  but never longer than seven.
- Git worktrees show the main repository as the project, not the worktree
  folder.
- Long project names in the agent row truncate instead of overflowing the
  status indicator.
- Thread-detail scroll fade clears when the scroller is at the bottom.
- Unknown `--provider` values warn on stderr instead of silently becoming
  Codex.
- Codex commit-message helper sessions stay out of the activity list, notch
  counts, and attention set.

## [0.2.0] - 2026-08-22

### Added

- "Answer from the notch" lets users answer Codex and Claude Code permission
  prompts with Deny, Allow, or a listed option. The setting is off by default.
  Grok, Gemini, Cursor, and OpenCode remain display-only. Privacy mode hides
  the prompt and disables its buttons.
- Session detail can reopen a Codex desktop thread or open another provider
  session or IDE separately from the captured terminal. Terminal.app and iTerm2
  also focus the recorded tab when the relay has a TTY or session id. Finder
  still reveals the working directory when no app, session, or terminal
  destination exists for another provider. Internal Codex helper sessions do
  not expose a dead open action.
- Homebrew cask install from this repository:
  `brew tap Aforno/agentnotch https://github.com/Aforno/AgentNotch` then
  `brew install --cask aforno/agentnotch/agent-notch`.

### Changed

- The product name is now "Agent Notch" (was "Agents Notch"). This rename is
  breaking for existing installs: the bundle identifier
  (`com.afonsoferreira.AgentNotch`), the local socket directory
  (`~/.agentnotch`), the relay binary (`~/.agentnotch/bin/agentnotch-hook`),
  the Grok hook file (`~/.grok/hooks/agentnotch.json`), the OpenCode plugin
  (`~/.config/opencode/plugins/agentnotch.js`), and the Homebrew cask token
  (`agent-notch`) all change. Reinstall hooks from the app and reinstall via
  `brew install --cask aforno/agentnotch/agent-notch`. Session history moves
  to `~/Library/Application Support/AgentNotch`.
- Collapsed notch provider icons drop the hairline ring. Stacked marks still
  sit on a black circle.
- Expanded notch width follows the active display. Thread detail sizes to its
  content and stays on screen. Inset controls and separators follow the outer
  notch curve.
- Removed the menu-bar extra. Open Activity Center from the notch, Command-1,
  or the global activity shortcut, and quit from Settings or Activity Center.
- Hook install is split by config shape (grouped, Cursor, OpenCode). Handler
  identity is one `{none, legacy, current}` matcher, and timeouts are named
  seconds or milliseconds (`IntegratedHookProvider` requires a unit per
  provider).
- Mapper stays a `HookEventName` switch. Skip, tool copy, and plan/goal
  snapshots live in `ProviderEventPolicy`. The hook process decodes, enriches,
  maps, and exits; Grok/Codex disk walks sit behind `ProviderHookEnricher`.
- Live events keep the session ID the mapper already namespaced. Restore still
  prefixes leftover bare history IDs, then persists. Ingest rebuilds
  `SessionIndex` once.
- Dropped `AGENTS.md`. Contributor conventions live in `CONTRIBUTING.md`.
- Repository conventions now describe the allowed disk walks: hooks stay
  push-only, while titles, hierarchy, and cold-start evidence may read
  provider-owned files. The Codex approval bridge is documented as a
  fail-open 4 MiB transcript-tail read, not a general parser.
- Dropped the unused `AgentProviderAdapter` / `HookProviderAdapter` layer.
  `AppRuntime` now talks to `ProviderIntegrationManager` directly.
- The package now uses Swift 6 language mode on every target.

### Fixed

- Provider icons with uneven SVG padding (Codex versus Grok) now share a
  vertical center in the collapsed notch.
- Final session-history writes on quit now supersede older saves already in
  flight, preserving the latest agent events.
- Restored approval rows complete when their recorded provider process is gone
  or its PID was recycled, so stale attention cannot keep the notch expanded
  after relaunch.
- Codex title enrichment now reads at most the last 4 MiB of
  `session_index.jsonl`, keeping short-lived hooks responsive as history grows.
- Session links accept only provider-owned HTTPS destinations, origin Open
  ignores a recycled PID, and update downloads always open the fixed official
  GitHub release page instead of a response-provided URL.
- Codex Open in Codex uses the parent thread ID for children, and keeps official
  title evidence after restore and later activity so helper ULIDs stay hidden.
- Clicking outside a selected notch thread now collapses the notch instead of
  leaving detail pinned until Back.
- The notch thread Back control uses the same 28-point hit target as the hover
  list chrome, so the chevron is no longer the only clickable pixels.
- Activity Center and Settings controls in the expanded notch now align with
  the macOS menu bar without reserving an empty row above the first agent.
- Activity Center no longer draws a system focus ring around the session
  list after a row is selected. Keyboard navigation is unchanged.
- Duplicate Claude-compatibility hooks under Grok no longer write `{}` to
  stdout. The relay stays silent for Claude, matching observer-only rules.
- Activity Center timeline titles ignore whitespace-only tool metadata.
- Claude Code observers now follow the documented hook schema: exec-form
  `command`/`args` and asynchronous handlers that cannot block or control
  permission, elicitation, AskUserQuestion, or ExitPlanMode behavior, plus the
  missing `PermissionDenied`, `Elicitation`, and `ElicitationResult` events.
  AskUserQuestion and ExitPlanMode surface as waiting. Existing installs are
  upgraded on launch.

## [0.1.1] - 2026-08-13

### Changed

- Notch hover list leads with the task and project instead of the provider name.
  Subagent roles use a compact capsule. Activity Center and Settings sit on
  their own chrome row so they no longer cover the first session.
- Prompt titles unwrap Grok `<user_query>` wrappers so the tag is not shown as
  the session task.
- Image-only follow-ups no longer replace a real session title. Grok's
  generated title is used when the prompt is just a wrapper or attachment.
  Codex memory-writer sessions stay out of the notch list.
- Codex rows use the thread title from `session_index.jsonl` instead of the
  last user message.

## [0.1.0] - 2026-08-11

### Added

- Native notch-attached status UI for local coding-agent activity.
- Observer-only lifecycle hook integrations for Codex, Claude Code, and Grok.
- Provider-neutral local event protocol over a private Unix socket.
- Structured plan, workflow, and subagent progress rendering.
- Reproducible CI and signed/notarized release packaging workflows.
- Activity Center with searchable, filterable local session history and
  detailed plans, workflows, relationships, files, and events.
- First-run setup, integration health checks, and menu-bar access for displays
  without a hardware notch.
- Observer-only Gemini CLI integration using its official lifecycle hooks.
- Observer-only OpenCode plugin and Cursor lifecycle-hook integrations.
- Optional actionable macOS notifications for waiting and failed agents.
- Source-application handoff using optional terminal and application origin
  metadata captured by the local relay.
- Configurable history retention, virtual-notch support, pointer-display
  following, and GitHub release checks.

### Changed

- Cold start no longer forces restored running sessions to completed. Dead
  origin processes complete immediately; other runners enter a short
  reconnecting (`unknown`) grace period until a live hook arrives.
- Multiple waiting sessions now form an explicit attention queue while routine
  activity remains collapsed.
- Parent rows surface waiting or failed descendant state.
- Settings window matches Activity Center chrome: resizable, minimizable, and
  pure-black transparent title bar with frame restoration.
- Settings controls use T3-style rows: title + detail, switch toggles, and
  compact dark pill buttons/pickers.
- Setup/onboarding window uses the same pure-black deep surface as Settings
  and Activity Center.
- Settings dropdowns use a T3-style dark pill trigger and solid borderless
  floating menu (no speech-bubble popover) with selected-row highlight.
