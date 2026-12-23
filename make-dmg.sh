#!/bin/bash
# Builds build/Soundz-VERSION.dmg. Ad-hoc signed by default, because an Apple Development certificate would put its
# owner's email address inside a public download. Set SIGN_ID to override.
set -euo pipefail
cd "$(dirname "$0")"
SIGN_ID="${SIGN_ID:--}" ./build.sh
VERSION=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' build/Soundz.app/Contents/Info.plist)
DMG="build/Soundz-$VERSION.dmg"
stage="$(mktemp -d)"; trap 'rm -rf "$stage"' EXIT
ditto build/Soundz.app "$stage/Soundz.app"
ln -s /Applications "$stage/Applications"
rm -f "$DMG"
hdiutil create -quiet -volname Soundz -srcfolder "$stage" -format UDZO "$DMG"
echo "Built $DMG"
