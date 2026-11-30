#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

# Default to a universal binary. Set MACCER_NATIVE_ONLY=1 for faster local builds.
args=(-c release --product Maccer)
if [[ "${MACCER_NATIVE_ONLY:-0}" != 1 ]]; then
  args+=(--arch arm64 --arch x86_64)
fi
swift build "${args[@]}"
bin_path="$(swift build "${args[@]}" --show-bin-path)"
app="$PWD/dist/Maccer.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS"
cp "$bin_path/Maccer" "$app/Contents/MacOS/Maccer"
cp Resources/Info.plist "$app/Contents/Info.plist"
mkdir -p "$app/Contents/Resources"
iconset="$PWD/dist/Maccer.iconset"
rm -rf "$iconset"
swift scripts/make-icon.swift "$iconset"
iconutil -c icns "$iconset" -o "$app/Contents/Resources/Maccer.icns"
rm -rf "$iconset"
chmod 755 "$app/Contents/MacOS/Maccer"
plutil -lint "$app/Contents/Info.plist"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
ditto -c -k --sequesterRsrc --keepParent "$app" "$PWD/dist/Maccer.zip"
echo "Built $app and dist/Maccer.zip"
