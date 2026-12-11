# Releasing Agent Notch

Production releases are Apple Silicon DMGs signed with a Developer ID
Application certificate, notarized and stapled by Apple, and published with a
SHA-256 checksum and Sparkle `appcast.xml`. Unsigned previews use a self-signed
preview certificate (or ad-hoc signing) and must be labeled as unnotarized.

## Prepare a release

1. Move entries in `CHANGELOG.md` from `Unreleased` to the new version section.
2. Bump `VERSION` (semver).
3. Run the verification suite:

   ```sh
   swift test
   swift test -c release
   ./script/package_release.sh --adhoc
   ./script/check_repository.sh
   ```

4. Commit and push a signed tag matching `v$(cat VERSION)` once CI is green.

Do not edit the SHA-256 in `Casks/agent-notch.rb` during prep; it belongs to the
notarized GitHub release DMG.

## Local signed & notarized build

Store notarytool credentials once:

```sh
xcrun notarytool store-credentials agent-notch-notary
```

Package with the identity from `security find-identity -p codesigning -v`:

```sh
AGENT_NOTCH_BUILD_NUMBER=1 ./script/package_release.sh \
  --identity "Developer ID Application: Example Name (TEAMID)" \
  --notarize \
  --keychain-profile agent-notch-notary
```

This builds arm64 release binaries, signs nested code (including Sparkle) with
hardened runtime, verifies the mounted DMG, signs/notarizes/staples the DMG,
checks Gatekeeper, and writes the DMG and `.sha256` to `dist/`.

To generate a signed Sparkle `appcast.xml` (using the base64 32-byte EdDSA seed
matching `Resources/SparklePublicEDKey`—never commit it):

```sh
SPARKLE_ED_PRIVATE_KEY="$(cat /path/to/sparkle-ed-private-key)" \
  ./script/generate_appcast.sh
```

## GitHub Release workflow

Both `Release` and `Nightly` set `AGENT_NOTCH_BUILD_NUMBER` (`CFBundleVersion`)
to the Unix timestamp at packaging start so Sparkle compares builds consistently
across channels.

Required Actions secrets for signed releases:

- `MACOS_CERTIFICATE` (base64 `.p12`) and `MACOS_CERTIFICATE_PASSWORD`
- `MACOS_SIGNING_IDENTITY`
- `APPLE_API_KEY_ID`, `APPLE_API_ISSUER_ID`, and `APPLE_API_PRIVATE_KEY` (`.p8`)
- `SPARKLE_ED_PRIVATE_KEY` (base64 EdDSA seed matching `Resources/SparklePublicEDKey`)

Pushing a `vX.Y.Z` tag validates it against `VERSION`, builds and notarizes the
DMG, signs `appcast.xml`, and publishes all assets to the GitHub release. The
`update-homebrew-cask` job opens a pull request with the published checksum
when the cask needs an update. Releases share a single `release` concurrency
group.

Keep **Allow GitHub Actions to create and approve pull requests** enabled in
the repository's Actions settings. On the cask pull request, select **Approve
workflows to run** if GitHub prompts for it, then merge once CI passes.

If the cask job fails after the release is published, rerun the failed job or
open a pull request with a cask update from the published checksum:

```sh
./script/update_cask.sh --version "$(tr -d '[:space:]' < VERSION)" \
  --checksum-file "dist/Agent-Notch-$(tr -d '[:space:]' < VERSION)-macOS-arm64.dmg.sha256"
```

## Unsigned prerelease

To tag an unsigned preview when Developer ID credentials are unavailable:

```sh
gh variable set RELEASE_MODE --repo Aforno/AgentNotch --body unsigned-prerelease
git tag -a "v$(cat VERSION)" -m "Agent Notch $(cat VERSION)"
git push origin "v$(cat VERSION)"
```

This signs with the preview certificate (or ad-hoc), marks the release as a
prerelease with a Gatekeeper warning, and leaves `Casks/agent-notch.rb`
untouched. When preview Sparkle keys are configured, it also publishes
`appcast.xml` to the rolling `stable-preview` prerelease so unsigned builds can
switch between Stable (`stable-preview`) and Nightly (`nightly-preview`) in
Settings. Remove the variable afterward so future tags default to signed
releases:

```sh
gh variable delete RELEASE_MODE --repo Aforno/AgentNotch
```

### Preview updater keys

Generate a dedicated Ed25519 key pair with Sparkle's `generate_keys --account
agentnotch-preview`:

- Store the public key in the Actions variable `SPARKLE_PREVIEW_ED_PUBLIC_KEY`.
- Export the private seed (`-x PATH`) and store its contents in the Actions
  secret `SPARKLE_PREVIEW_ED_PRIVATE_KEY` (keep a backup—installed previews pin
  this public key).

Run the Nightly workflow once with `force=true` to publish
`nightly-preview/appcast.xml`.

### Stable preview signing certificate

Ad-hoc signatures change every build, causing macOS to drop privacy grants
(like Automation) on update. Signing previews with a fixed self-signed
certificate preserves grants across updates (first install is still subject to
Gatekeeper):

```sh
./script/create_preview_certificate.sh ~/agentnotch-preview-cert
```

Store the output in the `PREVIEW_SIGNING_CERTIFICATE` and
`PREVIEW_SIGNING_CERTIFICATE_PASSWORD` Actions secrets and keep the folder
private. Locally, pass `--self-signed IDENTITY` to `script/package_release.sh`.

## Nightly builds

`.github/workflows/nightly.yml` runs daily at 02:00 UTC (or manually via
`workflow_dispatch`, where `force` defaults to `true`):

- Skips if `HEAD` matches the channel's publish marker (`nightly-published` or
  `nightly-preview-published`), retrying failed publishes on the next run.
- Publishes `Agent-Notch-Nightly-macOS-arm64.dmg`, its `.sha256`, and
  `appcast.xml` to the rolling `nightly` (signed) or `nightly-preview`
  (unsigned) prerelease, and keeps the DMG/checksum as a 7-day Actions artifact.
- Uses Developer ID signing when secrets are set unless opted out via
  `NIGHTLY_RELEASE_MODE=unsigned` or `RELEASE_MODE=unsigned-prerelease`.
- Never modifies `Casks/agent-notch.rb`.
