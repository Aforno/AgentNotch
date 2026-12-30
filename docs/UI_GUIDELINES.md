# UI guidelines

Shared styling lives in `Theme.swift`: true black surfaces, hairline separators,
raised white-opacity fills, a four-step white text ladder (`Palette`), one type
scale (`Fonts`), and state colors from `AgentState.color`. Do not use `.black`
font weights. Settings, Activity Center, and onboarding all use these tokens.
Settings rows pair a title and detail with trailing switches or menus.

Every interactive surface uses `NotchButtonStyle` (`.row`, `.glyph`, `.pill`,
`.prominent`, `.destructive`). Any height-capped surface must scroll so no
control is clipped. Notch panes use `ScrollingPane` to fit content and scroll
past their cap.

## Notch behavior

- Stay collapsed for routine tool, edit, and completion events; auto-expand only
  when an agent needs permission or an answer.
- When answering is enabled and a waiting session has `pendingReply`, show its
  prompt and actions above the session list. Privacy mode hides the prompt and
  disables its actions.
- Show the three most recently updated agent groups in the expanded list.
- Queue multiple waiting sessions and surface waiting or failed descendants on
  their parent row.
- `⌘1`, the notch chrome, or the global activity shortcut opens Activity Center.
- A clicked thread stays pinned until Back or an outside click.
- Thread detail shows Open in Codex / Open session / Open app and Open terminal
  as separate actions when both origins exist. Reveal repository appears only
  when no other destination exists for a non-Codex provider. Internal Codex
  helpers expose no origin action.

## Verification

UI and layout changes require `./script/build_and_run.sh --verify` plus visual
inspection of the packaged app at native scale. Include screenshots in PRs that
change layout.

Run `./script/simulate_notch.sh permission` with answering enabled. A single
short command should show both buttons in full without scrolling. Open details
and check that the command stays visible above those same actions.

| Clipped controls | Expected fit |
| --- | --- |
| ![Lower half of the buttons cut off](screenshots/permission-clipped.png) | ![Both buttons fully visible](screenshots/permission.png) |
