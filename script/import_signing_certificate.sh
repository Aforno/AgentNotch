#!/usr/bin/env bash
# Import a base64 PKCS#12 signing identity into a temporary CI keychain.
# Reads CERTIFICATE_BASE64 and CERTIFICATE_PASSWORD, adds the keychain to the
# user search list, and prints the identity's SHA-1 for `codesign --sign`.
set -euo pipefail

if [[ $# -ne 1 ]]; then
  echo "usage: $0 KEYCHAIN_PATH" >&2
  exit 2
fi
KEYCHAIN_PATH="$1"
: "${CERTIFICATE_BASE64:?missing CERTIFICATE_BASE64}"
: "${CERTIFICATE_PASSWORD:?missing CERTIFICATE_PASSWORD}"

CERTIFICATE_PATH="$(mktemp "${TMPDIR:-/tmp}/agentnotch-signing.XXXXXX")"
trap 'rm -f "$CERTIFICATE_PATH"' EXIT
KEYCHAIN_PASSWORD="$(openssl rand -hex 24)"

printf '%s' "$CERTIFICATE_BASE64" | /usr/bin/base64 -D > "$CERTIFICATE_PATH"
security create-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN_PATH"
security set-keychain-settings -lut 21600 "$KEYCHAIN_PATH"
security unlock-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN_PATH"
security import "$CERTIFICATE_PATH" \
  -P "$CERTIFICATE_PASSWORD" \
  -A \
  -t cert \
  -f pkcs12 \
  -k "$KEYCHAIN_PATH" >&2
security set-key-partition-list \
  -S apple-tool:,apple:,codesign: \
  -s \
  -k "$KEYCHAIN_PASSWORD" \
  "$KEYCHAIN_PATH" >/dev/null
security list-keychains -d user -s "$KEYCHAIN_PATH"

# Without -v so untrusted self-signed preview identities are listed too.
IDENTITY="$(security find-identity -p codesigning "$KEYCHAIN_PATH" | awk '/^ *1\)/ { print $2; exit }')"
if [[ -z "$IDENTITY" ]]; then
  echo "no code signing identity found in the imported certificate" >&2
  exit 1
fi
printf '%s\n' "$IDENTITY"
