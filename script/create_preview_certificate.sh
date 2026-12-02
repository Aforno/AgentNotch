#!/usr/bin/env bash
# Create the self-signed code signing certificate for unsigned previews.
# A fixed certificate keeps the app's designated requirement stable across
# updates, so macOS privacy grants survive Sparkle installs. Run once, store the
# outputs as Actions secrets, and keep a private backup.
set -euo pipefail

usage() {
  echo "usage: $0 OUTPUT_DIR" >&2
}

[[ $# -eq 1 ]] || { usage; exit 2; }
OUTPUT_DIR="$1"
COMMON_NAME="Agent Notch Preview"
# Apple's LibreSSL writes PKCS#12 files that `security import` accepts.
OPENSSL=/usr/bin/openssl

if [[ -e "$OUTPUT_DIR" && -n "$(ls -A "$OUTPUT_DIR")" ]]; then
  echo "output directory must be empty: $OUTPUT_DIR" >&2
  exit 1
fi
umask 077
mkdir -p "$OUTPUT_DIR"
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/agentnotch-preview-cert.XXXXXX")"
trap 'rm -rf "$WORK_DIR"' EXIT

cat > "$WORK_DIR/certificate.cnf" <<CNF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $COMMON_NAME
[ext]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
CNF

"$OPENSSL" req -x509 -newkey rsa:3072 -nodes -days 7300 \
  -config "$WORK_DIR/certificate.cnf" \
  -keyout "$WORK_DIR/key.pem" \
  -out "$WORK_DIR/certificate.pem" 2>/dev/null
PASSWORD="$("$OPENSSL" rand -hex 24)"
"$OPENSSL" pkcs12 -export \
  -inkey "$WORK_DIR/key.pem" \
  -in "$WORK_DIR/certificate.pem" \
  -name "$COMMON_NAME" \
  -passout "pass:$PASSWORD" \
  -out "$OUTPUT_DIR/preview-signing.p12"
/usr/bin/base64 -i "$OUTPUT_DIR/preview-signing.p12" > "$OUTPUT_DIR/preview-signing.p12.base64"
printf '%s' "$PASSWORD" > "$OUTPUT_DIR/preview-signing.password"

cat <<NEXT
Created $OUTPUT_DIR/preview-signing.p12 (SHA-1 $("$OPENSSL" x509 -in "$WORK_DIR/certificate.pem" -noout -fingerprint -sha1 | cut -d= -f2 | tr -d :))

Store it as Actions secrets, then keep the directory somewhere private:
  gh secret set PREVIEW_SIGNING_CERTIFICATE < "$OUTPUT_DIR/preview-signing.p12.base64"
  gh secret set PREVIEW_SIGNING_CERTIFICATE_PASSWORD < "$OUTPUT_DIR/preview-signing.password"
NEXT
