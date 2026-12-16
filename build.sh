#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
mode=${1:-debug}
case "$mode" in debug|release) ;; *) echo "Usage: ./build.sh [debug|release]" >&2; exit 2 ;; esac
root="$HOME/Library/Caches/MacVolumeBuild"
app="$root/mac-volume.app"
mkdir -p "$root"
for arch in arm64 x86_64; do
    flags=(-target "$arch-apple-macos26.0" -swift-version 6 -I "$root/$arch" )
    if [[ "$mode" == release ]]; then flags+=(-O -whole-module-optimization); else flags+=(-Onone -g -D DEBUG); fi
    mkdir -p "$root/$arch"
    objects=()
    for module in MacVolumeCore MacVolumeAudio MacVolumeControl; do
        swiftc "${flags[@]}" -parse-as-library -module-name "$module" -emit-module -emit-module-path "$root/$arch/$module.swiftmodule" \
            -emit-library -static Sources/"$module"/*.swift -o "$root/$arch/lib$module.a"
        objects+=("$root/$arch/lib$module.a")
    done
    swiftc "${flags[@]}" Sources/MacVolume/*.swift "${objects[@]}" -o "$root/$arch/mac-volume"
done
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp Resources/Info.plist "$app/Contents/"
mkdir -p "$root/AppIcon.iconset"
swift Scripts/Icon.swift "$root/AppIcon.iconset"
iconutil -c icns "$root/AppIcon.iconset" -o "$app/Contents/Resources/AppIcon.icns"
lipo -create "$root"/{arm64,x86_64}/mac-volume -output "$app/Contents/MacOS/mac-volume"
codesign --force --sign - --identifier com.macvolume.app "$app"
codesign --verify --strict "$app"
echo "$app"
