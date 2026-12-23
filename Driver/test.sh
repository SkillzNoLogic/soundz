#!/bin/bash
# Builds the driver into a temporary folder and tests it there. Nothing is installed.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
"$here/build.sh" "$tmp"
export SDKROOT="$(env -u SDKROOT xcrun --sdk macosx --show-sdk-path)"
clang -g -Wall -Wno-four-char-constants -framework CoreAudio -framework CoreFoundation "$here/test.c" -o "$tmp/test"
"$tmp/test" "$tmp/SoundzMic.driver"
