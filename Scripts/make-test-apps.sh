#!/bin/bash
# Builds the test signal sources used by the automated audio tests:
#
#   build/test-apps/ToneA.app                       com.macvolume.test.toneA
#   build/test-apps/ToneA.app/Contents/Frameworks/ToneA Helper.app
#                                                   com.macvolume.test.toneA.helper
#   build/test-apps/ToneB.app                       com.macvolume.test.toneB
#
# The nested helper mirrors how Chromium and Electron browsers ship their audio
# helper inside the app bundle.
set -euo pipefail
cd "$(dirname "$0")/.."

export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
swift build -c release --product vd-tone
BIN_DIR="$(swift build -c release --show-bin-path)"

OUT="build/test-apps"
rm -rf "$OUT"
mkdir -p "$OUT"

write_plist() {
    local path="$1" identifier="$2" name="$3" executable="$4"
    cat > "$path/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>${executable}</string>
    <key>CFBundleIdentifier</key>
    <string>${identifier}</string>
    <key>CFBundleName</key>
    <string>${name}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>26.0</string>
</dict>
</plist>
PLIST
}

make_app() {
    local dir="$1" identifier="$2" name="$3"
    mkdir -p "$dir/Contents/MacOS"
    cp "$BIN_DIR/vd-tone" "$dir/Contents/MacOS/vd-tone"
    write_plist "$dir" "$identifier" "$name" "vd-tone"
    codesign --force --sign - --identifier "$identifier" "$dir" >/dev/null
}

make_app "$OUT/ToneA.app" "com.macvolume.test.toneA" "ToneA"
make_app "$OUT/ToneA.app/Contents/Frameworks/ToneA Helper.app" "com.macvolume.test.toneA.helper" "ToneA Helper"
make_app "$OUT/ToneB.app" "com.macvolume.test.toneB" "ToneB"

echo "built test apps in $OUT"
