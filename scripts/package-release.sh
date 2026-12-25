#!/bin/bash
# Check a signed app and pack it: dist/NAME-VERSION.zip and its .sha256 file.
#
#   package-release.sh VERSION [CERTIFICATE_FILE]
#
# With CERTIFICATE_FILE, every program must be signed with the certificate whose
# SHA-1 hash that file holds.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/App/app.conf"
VERSION="${1:?Usage: package-release.sh VERSION [CERTIFICATE_FILE]}"
APP="$ROOT/dist/$APP_NAME.app"
CONTENTS="$APP/Contents"
fail() { echo "$1" >&2; exit 1; }
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

value() { /usr/libexec/PlistBuddy -c "Print :$1" "$CONTENTS/Info.plist"; }
[ "$(value CFBundleShortVersionString)" = "$VERSION" ] || fail "The app is not version $VERSION."
[ "$(value CFBundleIdentifier)" = "$BUNDLE_ID" ] || fail "The app has the wrong identifier."
codesign --verify --deep --strict "$APP"

# Nothing may run in the bundle except these three programs.
EXPECTED="$(printf '%s\n' "Helpers/ffmpeg" "Helpers/ffprobe" "MacOS/$EXECUTABLE")"
FOUND="$(cd "$CONTENTS" && {
  find . -type f -perm +111
  find . -type f -print0 | xargs -0 file | sed -n -e 's/ (for architecture [^)]*)//' -e 's/: *Mach-O.*//p'
} | sed 's/^\.\///' | sort -u)"
[ "$FOUND" = "$EXPECTED" ] || fail "Unexpected programs in the app: $FOUND"

CERTIFICATE=""
if [ -n "${2:-}" ]; then
  CERTIFICATE="$(tr -d '[:space:]' <"$2" | tr 'A-F' 'a-f')"
  [[ "$CERTIFICATE" =~ ^[0-9a-f]{40}$ ]] || fail "$2 does not hold a certificate's SHA-1 hash."
fi
while read -r PROGRAM; do
  for ARCH in arm64 x86_64; do
    lipo "$CONTENTS/$PROGRAM" -verify_arch "$ARCH" || fail "$PROGRAM is not built for $ARCH."
  done
  if [ -n "$CERTIFICATE" ]; then
    rm -f "$WORK"/certificate*
    codesign -d --extract-certificates="$WORK/certificate" "$CONTENTS/$PROGRAM" 2>/dev/null
    [ -f "$WORK/certificate0" ] || fail "$PROGRAM is not signed with a certificate."
    [ "$(shasum -a 1 "$WORK/certificate0" | cut -d' ' -f1)" = "$CERTIFICATE" ] || fail "$PROGRAM is signed with another certificate."
  fi
done <<<"$EXPECTED"

ARCHIVE="$ARCHIVE_NAME-$VERSION.zip"
cd "$ROOT/dist"
rm -f "$ARCHIVE" "$ARCHIVE.sha256"
ditto -c -k --norsrc --keepParent "$APP_NAME.app" "$ARCHIVE"
shasum -a 256 "$ARCHIVE" >"$ARCHIVE.sha256"
cat "$ARCHIVE.sha256"
