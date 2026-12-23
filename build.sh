#!/bin/bash
# Builds and signs build/Soundz.app.  ./build.sh && open build/Soundz.app
set -euo pipefail
cd "$(dirname "$0")"
export SDKROOT="$(env -u SDKROOT xcrun --sdk macosx --show-sdk-path)"
swift build -c release
APP=build/Soundz.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp "$(swift build -c release --show-bin-path)/Soundz" "$APP/Contents/MacOS/Soundz"
strip -S -x "$APP/Contents/MacOS/Soundz"      # drops debug info, which includes local folder names
cp Resources/Info.plist "$APP/Contents/Info.plist"
# A real certificate keeps the audio permission across rebuilds; ad-hoc works but macOS asks again each time.
SIGN_ID="${SIGN_ID:-$(security find-identity -v -p codesigning | grep -v CSSMERR | awk '/"/{print $2; exit}')}"
mkdir -p "$APP/Contents/Resources"
Driver/build.sh "$APP/Contents/Resources" "${SIGN_ID:--}"
codesign --force --sign "${SIGN_ID:--}" "$APP"
codesign --verify --strict "$APP"
echo "Built $APP"
