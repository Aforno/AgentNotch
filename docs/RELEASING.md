# Releasing Agent Notch

Production releases are Apple Silicon disk images with an Applications shortcut
for drag-to-install. The app and DMG are signed with a Developer ID Application
certificate. Apple notarizes the DMG, which carries the stapled ticket and ships
with a SHA-256 checksum. Unsigned prereleases contain ad-hoc or self-signed
apps and are labeled as previews. Never present them as notarized builds.

## Prepare the release

1. Move the relevant `CHANGELOG.md` entries from `Unreleased` into a versioned
   section.
2. Update `VERSION` using semantic versioning.
3. Run:

   ```sh
   swift test
   swift test -c release
   ./script/package_release.sh --adhoc
   ./script/check_repository.sh
   ```

4. Commit those changes and create a signed tag matching `v$(cat VERSION)`.

## Local signed and notarized package

Store App Store Connect credentials in a notarytool keychain profile once:

```sh
xcrun notarytool store-credentials agent-notch-notary
```

Then package with the exact Developer ID identity shown by
`security find-identity -p codesigning -v`:

```sh
AGENT_NOTCH_BUILD_NUMBER=1 ./script/package_release.sh \
  --identity "Developer ID Application: Example Name (TEAMID)" \
  --notarize \
  --keychain-profile agent-notch-notary
```

The script builds the release configuration for arm64 and signs nested code
(including Sparkle) and the app with hardened runtime. It verifies the
contents of the mounted DMG, then signs, notarizes, and staples the DMG.
It checks Gatekeeper acceptance before writing the final DMG and its
`.sha256` file under `dist/`.

Signed releases also publish a Sparkle `appcast.xml`. Generate it from the
final DMG with the EdDSA private key that matches `Resources/SparklePublicEDKey`:

```sh
SPARKLE_ED_PRIVATE_KEY="$(cat /path/to/sparkle-ed-private-key)" \
  ./script/generate_appcast.sh
```

The private key is the 32-byte EdDSA seed, base64-encoded. Never commit it. The
appcast enclosure URL is the GitHub release asset for that DMG. In-app updates
read `https://github.com/Aforno/AgentNotch/releases/latest/download/appcast.xml`.

## GitHub release workflow

Both `Release` and `Nightly` set `AGENT_NOTCH_BUILD_NUMBER` to Unix time in
seconds when packaging starts. This becomes `CFBundleVersion`, replacing the
independent `GITHUB_RUN_NUMBER` counters. Sparkle compares this value, so both
workflows use the same time-based ordering. Apps on the Stable channel check the
stable appcast; apps on the Nightly channel check the nightly appcast. Switching
channels clears any pending offer and checks the selected feed once, even with
automatic checks disabled. If the installed build is ahead of Stable, Settings
links to the latest stable release for manual installation.

The `Release` workflow requires these repository Actions secrets:

- `MACOS_CERTIFICATE`: base64-encoded Developer ID Application `.p12`
- `MACOS_CERTIFICATE_PASSWORD`: password for that `.p12`
- `MACOS_SIGNING_IDENTITY`: full Developer ID Application identity
- `APPLE_API_KEY_ID`: App Store Connect API key ID
- `APPLE_API_ISSUER_ID`: App Store Connect issuer ID
- `APPLE_API_PRIVATE_KEY`: complete `.p8` private-key contents
- `SPARKLE_ED_PRIVATE_KEY`: base64 EdDSA seed that matches
  `Resources/SparklePublicEDKey`

Push a signed `vX.Y.Z` tag only after CI passes. All tags share one `release`
concurrency group, so one GitHub release runs at a time. The workflow validates
that the tag matches `VERSION`, imports the temporary certificate, builds the
app, notarizes the DMG, creates the checksum, signs a Sparkle appcast, and publishes
the DMG, checksum, and `appcast.xml` to the GitHub release. After the GitHub
files are up, it points `Casks/agent-notch.rb` at that DMG and checksum and
pushes the cask bump to the default branch unless the cask already names a
newer version. Homebrew users on this tap pick that up with `brew update`.
Packaged apps check the appcast on launch and once a day. Users can install and
relaunch with one click or opt into automatic installation in Settings. The cask
sets `auto_updates true` so Homebrew
does not fight the in-app updater.

If the cask commit cannot push, update it locally from the published checksum:

```sh
./script/update_cask.sh --version "$(tr -d '[:space:]' < VERSION)" \
  --checksum-file "dist/Agent-Notch-$(tr -d '[:space:]' < VERSION)-macOS-arm64.dmg.sha256"
```

Do not rewrite the cask SHA-256 during release prep. The checksum belongs to the
notarized GitHub artifact, not a local ad-hoc rebuild.

Signing credentials are an external release gate. Never commit them to this
repository or print them in workflow logs.

## Unsigned prerelease

When signing credentials are unavailable and an unsigned preview is explicitly
approved, opt in before pushing the tag:

```sh
gh variable set RELEASE_MODE --repo Aforno/AgentNotch \
  --body unsigned-prerelease
git tag -a "v$(cat VERSION)" -m "Agent Notch $(cat VERSION)"
git push origin "v$(cat VERSION)"
```

The workflow signs the app with the preview certificate (or ad-hoc without
one), marks the GitHub release as a prerelease,
and puts a notarization and Gatekeeper warning at the top of its notes.
With preview update keys configured, tagged previews subscribe to the rolling
Nightly Preview feed. Otherwise the build uses manual updates. Tagged
previews leave the Homebrew cask unchanged. Include
the [beta tester guide](BETA_TESTING.md) when sharing a preview. After
the release succeeds, remove the temporary opt-in so later tags default back to
the signed release path:

```sh
gh variable delete RELEASE_MODE --repo Aforno/AgentNotch
```

For a local tester handoff without publishing a GitHub release, run
`./script/package_release.sh --adhoc` after the release checks. Share both
the DMG and its `.sha256`, identify the source commit, and explicitly label
the build as an unsigned beta that is not notarized by Apple.

### Enable in-app preview updates

Use Sparkle's `generate_keys --account agentnotch-preview` to generate a
dedicated Ed25519 key pair. Set the printed public key as the repository
Actions variable `SPARKLE_PREVIEW_ED_PUBLIC_KEY`. Export the corresponding
private seed with `generate_keys --account agentnotch-preview -x PATH` to a
private file and set its contents as the Actions secret
`SPARKLE_PREVIEW_ED_PRIVATE_KEY`. Keep a secure backup of the seed. Installed
previews pin its public key and need a manual reinstall if the key is lost.

Run the Nightly workflow once with `force` enabled to publish
`nightly-preview/appcast.xml`. If Developer ID credentials are also
configured, set `NIGHTLY_RELEASE_MODE=unsigned` to publish to that channel.
Existing manual previews need one manual install of an updater-enabled build.
To test the path, install one Nightly Preview, publish a higher build number
with the same key, then check, install, and confirm the app relaunches from
Applications. First installation remains subject to Gatekeeper.

### Keep preview signatures stable

Ad-hoc signatures change with every build, so macOS treats each update as a
new app and drops privacy grants such as Automation (Apple Events). Sign
previews with a fixed self-signed certificate instead. Its designated
requirement pins the certificate, not the build, so grants survive updates.
Gatekeeper still treats the app as unnotarized on first install.

```sh
./script/create_preview_certificate.sh ~/agentnotch-preview-cert
```

Follow its output to set the `PREVIEW_SIGNING_CERTIFICATE` and
`PREVIEW_SIGNING_CERTIFICATE_PASSWORD` Actions secrets, then keep the folder
somewhere private. Nightly and unsigned-prerelease builds use the certificate
when the secrets exist and fall back to ad-hoc signing otherwise. Locally, sign
with `./script/package_release.sh --self-signed IDENTITY`. Replacing the
certificate resets privacy grants once, like the first switch from ad-hoc.

## Nightly builds

Automated nightly builds run via `.github/workflows/nightly.yml`:

- Runs daily at 02:00 UTC and skips when `HEAD` matches the selected
  channel's publish marker (`nightly-published` or `nightly-preview-published`).
  The marker is written after release publishing and asset cleanup succeed.
  Failed publishing is retried on the next scheduled run regardless of commit age.
- Can also run manually via `workflow_dispatch`; `force` defaults to `true`
  to rebuild an already published commit. Set it to `false` to use the same skip
  check as scheduled runs.
- Packaging creates a versioned DMG in `dist/` and copies it to
  `Agent-Notch-Nightly-macOS-arm64.dmg`. Only the fixed Nightly DMG, its
  `.sha256` checksum, and any generated `appcast.xml` are published to the
  rolling `nightly` or `nightly-preview` prerelease. The DMG and checksum are also kept in the
  Actions artifact for 7 days. Obsolete versioned release assets are removed.
- Signs and notarizes if Developer ID credentials are configured in repository
  secrets; falls back to an unnotarized preview if secrets are unavailable or
  if opted out via `NIGHTLY_RELEASE_MODE=unsigned` or
  `RELEASE_MODE=unsigned-prerelease`.
- Signed nightlies also publish a Sparkle `appcast.xml` to the `nightly`
  release when `SPARKLE_ED_PRIVATE_KEY` is set. Apps on the Nightly update
  channel (Settings → General) read
  `https://github.com/Aforno/AgentNotch/releases/download/nightly/appcast.xml`.
- Preview nightlies publish to `nightly-preview`, signed with the preview
  certificate when configured. With the preview key pair, they publish an
  appcast whose archives carry Ed25519 signatures.
- Preview runs delete the signed `nightly` release while it is a published
  prerelease that only holds legacy ZIP builds, so it stops offering them.
- Does not modify `Casks/agent-notch.rb`.
