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
identity="${MACCER_SIGN_IDENTITY:--}"
if [[ "$identity" == "-" ]]; then
  codesign --force --sign - "$app"
else
  codesign --force --sign "$identity" --options runtime --timestamp "$app"
fi
codesign --verify --deep --strict "$app"
rm -f "$PWD/dist/Maccer.zip"
ditto -c -k --sequesterRsrc --keepParent "$app" "$PWD/dist/Maccer.zip"
echo "Built $app and dist/Maccer.zip"
