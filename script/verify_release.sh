#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_BUNDLE="$ROOT_DIR/dist/Agent Notch.app"
REQUIRE_NOTARIZED=false
PREVIEW_UPDATES=false

usage() {
  echo "usage: $0 [--app PATH] [--require-notarized] [--preview-updates]" >&2
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --app)
      [[ $# -ge 2 ]] || { usage; exit 2; }
      APP_BUNDLE="$2"
      shift 2
      ;;
    --require-notarized)
      REQUIRE_NOTARIZED=true
      shift
      ;;
    --preview-updates)
      PREVIEW_UPDATES=true
      shift
      ;;
    *)
      usage
      exit 2
      ;;
  esac
done

EXPECTED_VERSION="$(tr -d '[:space:]' < "$ROOT_DIR/VERSION")"
INFO_PLIST="$APP_BUNDLE/Contents/Info.plist"
APP_BINARY="$APP_BUNDLE/Contents/MacOS/AgentsNotch"
HOOK_BINARY="$APP_BUNDLE/Contents/Resources/bin/agentnotch-hook"
PROVIDER_RESOURCES="$APP_BUNDLE/Contents/Resources/AgentsNotch_AgentsNotch.bundle"

for required_path in "$INFO_PLIST" "$APP_BINARY" "$HOOK_BINARY"; do
  if [[ ! -f "$required_path" ]]; then
    echo "missing release artifact: $required_path" >&2
    exit 1
  fi
done

# SwiftPM can copy raw SVGs or use Xcode's compiled asset catalog layout.
if [[ ! -d "$PROVIDER_RESOURCES/ProviderIcons.xcassets" && \
      ! -f "$PROVIDER_RESOURCES/Contents/Resources/Assets.car" && \
      ! -f "$PROVIDER_RESOURCES/Assets.car" ]]; then
  echo "missing provider icon resources: $PROVIDER_RESOURCES" >&2
  exit 1
fi

if [[ ! -x "$APP_BINARY" || ! -x "$HOOK_BINARY" ]]; then
  echo "release executables must be executable" >&2
  exit 1
fi

ACTUAL_VERSION="$(plutil -extract CFBundleShortVersionString raw "$INFO_PLIST")"
if [[ "$ACTUAL_VERSION" != "$EXPECTED_VERSION" ]]; then
  echo "bundle version $ACTUAL_VERSION does not match VERSION $EXPECTED_VERSION" >&2
  exit 1
fi

if ! APPLE_EVENTS_USAGE_DESCRIPTION="$(
  plutil -extract NSAppleEventsUsageDescription raw "$INFO_PLIST" 2>/dev/null
)" || [[ -z "$APPLE_EVENTS_USAGE_DESCRIPTION" ]]; then
  echo "release app must explain why it sends Apple events" >&2
  exit 1
fi

EXPECTED_SPARKLE_KEY="$(tr -d '[:space:]' < "$ROOT_DIR/Resources/SparklePublicEDKey")"
EXPECTED_SPARKLE_FEED="https://github.com/Aforno/AgentNotch/releases/latest/download/appcast.xml"
if [[ "$PREVIEW_UPDATES" == true ]]; then
  EXPECTED_SPARKLE_KEY="${SPARKLE_PREVIEW_ED_PUBLIC_KEY:?missing preview update public key}"
  EXPECTED_SPARKLE_FEED="https://github.com/Aforno/AgentNotch/releases/download/nightly-preview/appcast.xml"
fi
ACTUAL_SPARKLE_KEY="$(plutil -extract SUPublicEDKey raw "$INFO_PLIST")"
ACTUAL_SPARKLE_FEED="$(plutil -extract SUFeedURL raw "$INFO_PLIST")"
if [[ "$ACTUAL_SPARKLE_KEY" != "$EXPECTED_SPARKLE_KEY" ]]; then
  echo "bundle Sparkle public key does not match the release configuration" >&2
  exit 1
fi
if [[ "$ACTUAL_SPARKLE_FEED" != "$EXPECTED_SPARKLE_FEED" ]]; then
  echo "bundle Sparkle feed URL does not match the release configuration" >&2
  exit 1
fi
if [[ "$(plutil -extract SUAutomaticallyUpdate raw "$INFO_PLIST")" != "false" ]]; then
  echo "release app must not download and install updates silently" >&2
  exit 1
fi
if [[ ! -d "$APP_BUNDLE/Contents/Frameworks/Sparkle.framework" ]]; then
  echo "release app must embed Sparkle.framework" >&2
  exit 1
fi

APP_FILE_DESCRIPTION="$(file "$APP_BINARY")"
HOOK_FILE_DESCRIPTION="$(file "$HOOK_BINARY")"
if [[ "$APP_FILE_DESCRIPTION" != *arm64* ]]; then
  echo "release app must contain an arm64 executable" >&2
  exit 1
fi
if [[ "$HOOK_FILE_DESCRIPTION" != *arm64* ]]; then
  echo "release hook must contain an arm64 executable" >&2
  exit 1
fi

# Do not use grep -q here: under pipefail it exits before strings finishes,
# strings receives SIGPIPE (141), and the condition incorrectly fails open.
if strings "$APP_BINARY" | grep -F 'Enable debug simulator' >/dev/null; then
  echo "release app contains debug-only simulator UI" >&2
  exit 1
fi

codesign --verify --deep --strict --verbose=2 "$APP_BUNDLE"

SIGNING_DETAILS="$(codesign --display --verbose=2 "$APP_BUNDLE" 2>&1)"
# Ad-hoc and self-signed previews have no Team ID; Developer ID builds do.
IS_PREVIEW_SIGNATURE=false
[[ "$SIGNING_DETAILS" == *"TeamIdentifier=not set"* ]] && IS_PREVIEW_SIGNATURE=true
EXPECTED_MANUAL_UPDATES=false
EXPECTED_AUTOMATIC_CHECKS=true
if [[ "$PREVIEW_UPDATES" == true && "$IS_PREVIEW_SIGNATURE" != true ]]; then
  echo "preview update packages must not carry a Developer ID signature" >&2
  exit 1
elif [[ "$PREVIEW_UPDATES" != true && "$IS_PREVIEW_SIGNATURE" == true ]]; then
  EXPECTED_MANUAL_UPDATES=true
  EXPECTED_AUTOMATIC_CHECKS=false
fi
if [[ "$(plutil -extract AgentNotchManualUpdates raw "$INFO_PLIST")" != "$EXPECTED_MANUAL_UPDATES" || \
      "$(plutil -extract SUEnableAutomaticChecks raw "$INFO_PLIST")" != "$EXPECTED_AUTOMATIC_CHECKS" || \
      "$(plutil -extract SUVerifyUpdateBeforeExtraction raw "$INFO_PLIST")" != "$PREVIEW_UPDATES" ]]; then
  echo "bundle Sparkle settings do not match the release configuration" >&2
  exit 1
fi

APP_ENTITLEMENTS_PLIST="$(mktemp "${TMPDIR:-/tmp}/agentnotch-entitlements.XXXXXX")"
trap 'rm -f "$APP_ENTITLEMENTS_PLIST"' EXIT
codesign --display --entitlements "$APP_ENTITLEMENTS_PLIST" --xml "$APP_BUNDLE" 2>/dev/null
if [[ "$(
  /usr/libexec/PlistBuddy \
    -c 'Print :com.apple.security.automation.apple-events' \
    "$APP_ENTITLEMENTS_PLIST" \
    2>/dev/null || true
)" != "true" ]]; then
  echo "release app must be signed with the Apple Events automation entitlement" >&2
  exit 1
fi

if [[ "$REQUIRE_NOTARIZED" == true ]]; then
  xcrun stapler validate "$APP_BUNDLE"
  spctl --assess --type execute --verbose=4 "$APP_BUNDLE"
fi

echo "Release verification passed: $APP_BUNDLE"
