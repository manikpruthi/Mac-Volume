#!/bin/bash
# Compatibility installer. For a build without installation use ./build.sh.
set -euo pipefail
cd "$(dirname "$0")/.."
./build.sh "${1:-release}"
sourceApp="$HOME/Library/Caches/Mac-VolumeBuild/Mac-Volume.app"
target="${MAC_VOLUME_INSTALL_DIR:-/Applications}/Mac-Volume.app"
if [[ -e "$target" ]]; then
    [[ "$target" != "$sourceApp" && ! -L "$target" ]] || exit 1
    [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$target/Contents/Info.plist")" == com.macvolume.app ]] || exit 1
    rm -rf "$target"
fi
ditto "$sourceApp" "$target"
codesign --verify --strict "$target"
echo "Installed $target"
