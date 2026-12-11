# Security Policy

## Reporting a vulnerability

Use GitHub's private vulnerability reporting for this repository. Do not post
vulnerability details, proof-of-concept code, credentials, or private data in a
public issue. If private reporting is unavailable, contact the maintainer on
GitHub only to establish a private channel.

Include the affected version, attack path, impact, and a minimal synthetic
reproduction.

Security fixes target the latest release and `main`.

## Scope and trust boundaries

Agent Notch is a local, non-sandboxed macOS app (macOS account isolation +
private Unix socket permissions). In scope are the app, relay binary, wire
format, session store, provider config installers, release scripts, and GitHub
Actions workflows.

- **Socket access**: `~/.agentnotch` is mode `0700` and `agent.sock` is mode
  `0600`. Same-user processes can connect; other local users must not be able
  to read from or write to it. Individual payloads are capped at 1 MiB.
- **Untrusted hook input**: Payload text, paths, URLs, and tool inputs are
  untrusted data and must never become shell input, hook config, code, or
  automatic navigation.
- **Passive by default**: Provider hooks only observe unless **Answer from the
  notch** is enabled (Codex, Claude Code, and OpenCode). Even then, the app
  never grants automatically, Privacy mode disables all answers, and unanswered
  or timed-out hooks fall back to the provider's own prompt.
- **Provider files**: Integration edits are atomic and idempotent, preserve
  unrelated user settings, file permissions, and symlinked dotfiles, and remove
  only Agent Notch entries. Provider-owned file reads are limited to metadata
  enrichment (titles, hierarchy, workflows, and a bounded 8 MiB tail read of
  Codex transcripts for `approvals_reviewer`).
- **Updates & networking**: No analytics, telemetry, or source upload. Update
  checks fetch only the GitHub Releases Sparkle appcast (no system profile data)
  and verify Ed25519 signatures before extracting archives. Production releases
  are Developer ID signed, hardened-runtime, notarized, and stapled.

## Out of scope

- Cosmetic UI bugs or provider lifecycle mismatches with no security impact.
- A same-user process sending forged display-only events without privilege
  escalation, code execution, data disclosure, or persistent config impact.
- Breakage caused solely by an upstream provider changing its hook format.
- Local `--adhoc` builds, which are not intended for distribution.
