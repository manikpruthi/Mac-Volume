#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
./build.sh release
root="$HOME/Library/Caches/MacVolumeBuild"
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Resources/Info.plist)
stage=$(mktemp -d "$root/stage.XXXXXX")
trap 'rm -rf "$stage"' EXIT
mkdir -p release
ditto "$root/mac-volume.app" "$stage/mac-volume.app"
ln -s /Applications "$stage/Applications"
base="release/mac-volume-$version"
hdiutil create -ov -format UDZO -volname mac-volume -srcfolder "$stage" "$base.dmg"
ditto -c -k --keepParent "$stage/mac-volume.app" "$base.zip"
