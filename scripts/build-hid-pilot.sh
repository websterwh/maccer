#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
# The experimental pilot is separate from the production application and is
# never installed or launched by a standard release build.
./scripts/build-hid-probe.sh
sdk="$PWD/.build/vhid-sdk"
out="$PWD/.build/hid-probe"
xcrun clang++ -std=c++2b -O2 -fobjc-arc -mmacosx-version-min=13.0 \
  -isystem "$sdk/include" -isystem "$sdk/vendor/vendor/include" \
  -c Tools/HIDPilot/bridge.mm -o "$out/bridge.o"
swiftc -O -target "$(uname -m)-apple-macosx13.0" \
  -import-objc-header Tools/HIDPilot/bridge.h Sources/MaccerCore/*.swift Tools/HIDPilot/main.swift \
  "$out/bridge.o" "$out/pool.o" -lc++ -framework AppKit -framework IOKit \
  -framework CoreGraphics -framework SystemConfiguration -o "$out/MaccerHIDPilot"
echo "Built $out/MaccerHIDPilot (not installed or activated)"
