#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
# Build the optional, bounded preview helper. The probe validates the pinned
# SDK and prepares the local checkout; the helper has no always-on service.
./scripts/build-hid-probe.sh
sdk="$PWD/.build/vhid-sdk"
out="$PWD/.build/hid-probe"
arches=("$(uname -m)")
if [[ "${MACCER_HID_UNIVERSAL:-0}" == 1 ]]; then
  arches=(arm64 x86_64)
fi
bins=()
for arch in "${arches[@]}"; do
  mkdir -p "$out/$arch"
  xcrun clang -arch "$arch" -isystem "$sdk/vendor/vendor/include" -fno-objc-arc -mmacosx-version-min=13.0 -c \
    "$sdk/vendor/vendor/src/pqrs/osx/autorelease_pool/PQRSOSXAutoreleasePoolImpl.m" -o "$out/$arch/pool.o"
  xcrun clang++ -arch "$arch" -std=c++2b -O2 -fobjc-arc -mmacosx-version-min=13.0 \
    -isystem "$sdk/include" -isystem "$sdk/vendor/vendor/include" \
    -c Tools/HIDPilot/bridge.mm -o "$out/$arch/bridge.o"
  swiftc -O -target "$arch-apple-macosx13.0" \
    -import-objc-header Tools/HIDPilot/bridge.h Sources/MaccerCore/*.swift Tools/HIDPilot/main.swift \
    "$out/$arch/bridge.o" "$out/$arch/pool.o" -lc++ -framework AppKit -framework IOKit \
    -framework CoreGraphics -framework SystemConfiguration -o "$out/$arch/MaccerHIDPilot"
  bins+=("$out/$arch/MaccerHIDPilot")
done
if [[ "${#bins[@]}" == 1 ]]; then
  cp "${bins[0]}" "$out/MaccerHIDPilot"
else
  lipo -create "${bins[@]}" -output "$out/MaccerHIDPilot"
fi
echo "Built $out/MaccerHIDPilot (not installed or activated)"
