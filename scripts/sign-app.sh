#!/bin/bash
# Sign the app and the programs inside it, innermost first.
#
# SIGN_IDENTITY is the SHA-1 hash or name of a code signing identity, optionally in
# the keychain SIGN_KEYCHAIN. Without it the signature is ad hoc, for local use.
# For a Developer ID certificate, also set SIGN_TIMESTAMP=1: notarization needs it.
set -euo pipefail
APP="${1:?Usage: sign-app.sh path/to/App.app}"

OPTIONS=(--force --sign "${SIGN_IDENTITY:--}" --options runtime)
if [ -n "${SIGN_KEYCHAIN:-}" ]; then OPTIONS+=(--keychain "$SIGN_KEYCHAIN"); fi
if [ "${SIGN_TIMESTAMP:-0}" = 1 ]; then OPTIONS+=(--timestamp); else OPTIONS+=(--timestamp=none); fi

for TOOL in ffmpeg ffprobe; do
  codesign "${OPTIONS[@]}" "$APP/Contents/Helpers/$TOOL"
done
codesign "${OPTIONS[@]}" "$APP"
codesign --verify --deep --strict "$APP"
