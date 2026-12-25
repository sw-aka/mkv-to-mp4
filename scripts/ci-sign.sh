#!/bin/bash
# Sign dist/ with the release certificate and pack it, on a GitHub Actions runner.
#
# The certificate comes from the environment as a base64 PKCS#12 file and lives in
# a temporary keychain that is deleted when the script ends.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/App/app.conf"
VERSION="${1:?Usage: ci-sign.sh VERSION}"
: "${MKV_TO_MP4_SIGNING_P12_BASE64:?Set this secret in the release environment}"
: "${MKV_TO_MP4_SIGNING_P12_PASSWORD:?Set this secret in the release environment}"
CERTIFICATE="$ROOT/scripts/signing-certificate.sha1"
[ -f "$CERTIFICATE" ] || { echo "scripts/signing-certificate.sha1 is missing." >&2; exit 1; }

umask 077
WORK="$(mktemp -d)"
KEYCHAIN="$WORK/signing.keychain-db"
trap 'security delete-keychain "$KEYCHAIN" 2>/dev/null || true; rm -rf "$WORK"' EXIT

PASSWORD="$(openssl rand -hex 32)"
printf '%s' "$MKV_TO_MP4_SIGNING_P12_BASE64" | base64 --decode >"$WORK/signing.p12"
security create-keychain -p "$PASSWORD" "$KEYCHAIN"
security set-keychain-settings -lut 3600 "$KEYCHAIN"
security unlock-keychain -p "$PASSWORD" "$KEYCHAIN"
security import "$WORK/signing.p12" -k "$KEYCHAIN" -f pkcs12 -P "$MKV_TO_MP4_SIGNING_P12_PASSWORD" -x -T /usr/bin/codesign >/dev/null
rm -f "$WORK/signing.p12"
unset MKV_TO_MP4_SIGNING_P12_BASE64 MKV_TO_MP4_SIGNING_P12_PASSWORD
security set-key-partition-list -S apple:,codesign: -s -k "$PASSWORD" "$KEYCHAIN" >/dev/null
# codesign only finds keys in keychains on the search list. Deleting the keychain removes it again.
security list-keychains -d user | xargs security list-keychains -d user -s "$KEYCHAIN"

umask 022
SIGN_IDENTITY="$(tr -d '[:space:]' <"$CERTIFICATE")" SIGN_KEYCHAIN="$KEYCHAIN" \
  "$ROOT/scripts/sign-app.sh" "$ROOT/dist/$APP_NAME.app"
"$ROOT/scripts/package-release.sh" "$VERSION" "$CERTIFICATE"
