# Contributing

Bug reports, focused fixes, docs, and provider integrations are welcome.

## Setup

Requires an Apple Silicon Mac (macOS 14+), Swift 6, and Git.

```sh
./script/build_and_run.sh --verify
```

Before opening a PR, run the full check suite:

```sh
swift test
swift test -c release
./script/package_release.sh --adhoc
./script/check_repository.sh
```

## Guidelines

- Keep PRs focused and describe the user-visible change.
- Add tests for reducer, protocol, socket, persistence, or installer changes.
- Provider integrations must preserve unrelated user config, stay idempotent,
  and remain passive observers by default.
- Never commit build output, release archives, credentials, local agent data,
  or scraped caches.
- Update `CHANGELOG.md` for user-visible changes.
- Include screenshots for meaningful UI changes (see
  [docs/UI_GUIDELINES.md](docs/UI_GUIDELINES.md)).

Contributions are licensed under [LICENSE](LICENSE). Report security issues
privately per [SECURITY.md](SECURITY.md).
