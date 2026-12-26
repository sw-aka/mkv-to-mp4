#!/bin/bash
# Build the app into dist/. Needs only Xcode or its command line tools.
# The first run also builds the bundled FFmpeg, which takes several minutes.
#
#   VERSION=1.2.3 ./build.sh     sets the version; without it, 0.0.0
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
source "$ROOT/App/app.conf"
VERSION="${VERSION:-0.0.0}"
APP="$ROOT/dist/$APP_NAME.app"
CONTENTS="$APP/Contents"
FFMPEG="$ROOT/.build/ffmpeg"

"$ROOT/scripts/build-ffmpeg.sh"

echo "Building $APP_NAME $VERSION..."
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
rm -rf "$APP"
mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Helpers" "$CONTENTS/Resources/Licenses"

for ARCH in arm64 x86_64; do
  swiftc -swift-version 5 -O -target "$ARCH-apple-macos$MINIMUM_MACOS" \
    "$ROOT"/Sources/App/*.swift -o "$WORK/$ARCH"
done
lipo -create "$WORK/arm64" "$WORK/x86_64" -output "$CONTENTS/MacOS/$EXECUTABLE"
cp "$FFMPEG/bin/ffmpeg" "$FFMPEG/bin/ffprobe" "$CONTENTS/Helpers/"
strip -x "$CONTENTS/MacOS/$EXECUTABLE" "$CONTENTS/Helpers/ffmpeg" "$CONTENTS/Helpers/ffprobe" 2>/dev/null

cp "$ROOT/App/Info.plist" "$CONTENTS/Info.plist"
set_value() { /usr/libexec/PlistBuddy -c "Add :$1 string $2" "$CONTENTS/Info.plist"; }
set_value CFBundleExecutable "$EXECUTABLE"
set_value CFBundleIdentifier "$BUNDLE_ID"
set_value CFBundleName "$APP_NAME"
set_value CFBundleDisplayName "$APP_NAME"
set_value CFBundleShortVersionString "$VERSION"
set_value CFBundleVersion "$VERSION"
set_value LSMinimumSystemVersion "$MINIMUM_MACOS"
set_value NSServices:0:NSPortName "$APP_NAME"
set_value ProjectRepositoryURL "https://github.com/$REPOSITORY"

cp "$ROOT/LICENSE" "$CONTENTS/Resources/Licenses/LICENSE.txt"
cp "$ROOT/THIRD-PARTY-NOTICES.md" "$CONTENTS/Resources/Licenses/THIRD-PARTY-NOTICES.txt"
cp "$FFMPEG"/licenses/* "$CONTENTS/Resources/Licenses/"

swiftc -O "$ROOT/scripts/make-icon.swift" -o "$WORK/make-icon"
"$WORK/make-icon" "$WORK/icon.png"
mkdir "$WORK/AppIcon.iconset"
for SIZE in 16 32 128 256 512; do
  sips -z "$SIZE" "$SIZE" "$WORK/icon.png" --out "$WORK/AppIcon.iconset/icon_${SIZE}x${SIZE}.png" >/dev/null
  sips -z $((SIZE * 2)) $((SIZE * 2)) "$WORK/icon.png" --out "$WORK/AppIcon.iconset/icon_${SIZE}x${SIZE}@2x.png" >/dev/null
done
iconutil --convert icns "$WORK/AppIcon.iconset" --output "$CONTENTS/Resources/AppIcon.icns"

"$ROOT/scripts/sign-app.sh" "$APP"
echo "Built $APP"
