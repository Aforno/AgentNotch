# Beta testing

Agent Notch is a pre-1.0 beta for Apple Silicon Macs (macOS 14+). Unsigned
previews are not notarized by Apple.

## Install

Follow the [nightly preview install steps](../README.md#nightly-preview-unsigned-beta).
Keep the release URL—nightly builds can share a version number, so the date and
commit in the release notes identify the build you tested.

## Checklist

1. **Setup**: Connect a provider you already use and follow any trust prompts.
   Existing provider hooks should stay intact.
2. **Routine work**: Run a normal coding task. Hover the notch to see live
   activity, open Activity Center (`⌘1`), and verify the session, repo, and
   state. Moving the pointer away should leave the notch collapsed.
3. **Attention & answers**: Trigger a permission or question prompt and verify
   the notch expands (Grok Build desktop does not report native approval prompts). Optionally enable
   **Settings → Alerts & Privacy → Answer from the notch** for Codex, Claude
   Code, or OpenCode and answer from the notch or a notification.
4. **Completion**: Finish the task, confirm it settles in Activity Center, and
   test the session's open action (IDE, terminal, or Finder).
5. **Restart & updates**: Quit via **Settings → General → Quit Agent Notch**,
   reopen, and verify history persists. Check **Settings → General → Updates**
   (in-app update if **Check for Updates** is shown, or manual replacement if
   **View Downloads** is shown).
6. **Uninstall hook**: Remove the integration in **Settings → Integrations** and
   confirm your provider still runs normally with other hooks preserved.

If you use an external display or a Mac without a physical notch, also check the
display preference and virtual notch in **Settings → General**.

## Reporting issues

Use the [bug report form](https://github.com/Aforno/AgentNotch/issues/new?template=bug_report.yml)
and include the release URL (or nightly date and commit), macOS version, Mac
model, provider version, and steps to reproduce. Cropped screenshots help for
layout issues (redact private task text).

## Cutting a local preview

```sh
swift test -c release
./script/check_repository.sh
./script/package_release.sh --adhoc
```

Share both the DMG and `.sha256` from `dist/` with the source commit, labeled as
an unsigned, unnotarized beta. For GitHub-hosted previews, use the Nightly
workflow or the [unsigned prerelease workflow](RELEASING.md#unsigned-prerelease).
