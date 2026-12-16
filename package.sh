#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
./build.sh release
root="$HOME/Library/Caches/Mac-VolumeBuild"
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Resources/Info.plist)
stage=$(mktemp -d "$root/stage.XXXXXX")
trap 'rm -rf "$stage"' EXIT
mkdir -p release
ditto "$root/Mac-Volume.app" "$stage/Mac-Volume.app"
ln -s /Applications "$stage/Applications"
base="release/Mac-Volume-$version"
hdiutil create -ov -format UDZO -volname Mac-Volume -srcfolder "$stage" "$base.dmg"
ditto -c -k --keepParent "$stage/Mac-Volume.app" "$base.zip"
