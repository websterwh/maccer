#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ "$(id -u)" == 0 ]]; then
  echo "Run this synthetic test without sudo." >&2
  exit 3
fi
sdk="$PWD/.build/vhid-sdk"
revision=a4477caeb2f02fedb3cdc0b1e5b01cd85ecc8f44
if [[ ! -d "$sdk/.git" || "$(git -C "$sdk" rev-parse HEAD)" != "$revision" || -n "$(git -C "$sdk" status --porcelain)" ]]; then
  echo "Build the pinned HID SDK with scripts/build-hid-probe.sh first." >&2
  exit 1
fi
out="$(mktemp -d "${TMPDIR:-/tmp}/maccer-dispatcher-smoke.XXXXXXXX")"
trap 'rm -rf "$out"' EXIT
xcrun clang -isystem "$sdk/vendor/vendor/include" -fno-objc-arc -mmacosx-version-min=13.0 -c \
  "$sdk/vendor/vendor/src/pqrs/osx/autorelease_pool/PQRSOSXAutoreleasePoolImpl.m" -o "$out/pool.o"
xcrun clang++ -std=c++2b -O2 -fobjc-arc -mmacosx-version-min=13.0 \
  -isystem "$sdk/include" -isystem "$sdk/vendor/vendor/include" \
  Tests/HIDPilot/DispatcherProgressSmoke.mm "$out/pool.o" \
  -framework AppKit -framework IOKit -framework CoreGraphics -framework SystemConfiguration -o "$out/check"
"$out/check"
