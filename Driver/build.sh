#!/bin/bash
# Usage: Driver/build.sh OUTPUT_DIR [SIGN_ID]   → OUTPUT_DIR/SoundzMic.driver
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
export SDKROOT="$(env -u SDKROOT xcrun --sdk macosx --show-sdk-path)"
D="$1/SoundzMic.driver"
rm -rf "$D"
mkdir -p "$D/Contents/MacOS"
clang -bundle -O2 -Wall -Werror -fvisibility=hidden -mmacosx-version-min=26.0 -framework CoreAudio -framework CoreFoundation \
    "$here/SoundzMic.c" -o "$D/Contents/MacOS/SoundzMic"
cp "$here/Info.plist" "$D/Contents/Info.plist"
codesign --force --sign "${2:--}" "$D"
