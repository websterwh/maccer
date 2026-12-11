#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
# Opt-in build only; standard Maccer releases remain SDK/dependency-free.
# Pin the SDK to the tested protocol-7 revision, not a floating branch.
sdk="$PWD/.build/vhid-sdk"
revision=a4477caeb2f02fedb3cdc0b1e5b01cd85ecc8f44
if [[ ! -d "$sdk/.git" ]]; then
  git clone --depth 1 --branch v8.9.0 https://github.com/pqrs-org/Karabiner-DriverKit-VirtualHIDDevice.git "$sdk"
fi
if [[ "$(git -C "$sdk" rev-parse HEAD)" != "$revision" ]] || [[ -n "$(git -C "$sdk" status --porcelain)" ]]; then
  echo 'SDK checkout is not the expected clean revision.' >&2
  exit 1
fi
out="$PWD/.build/hid-probe"
mkdir -p "$out"
xcrun clang -isystem "$sdk/vendor/vendor/include" -fno-objc-arc -mmacosx-version-min=13.0 -c \
  "$sdk/vendor/vendor/src/pqrs/osx/autorelease_pool/PQRSOSXAutoreleasePoolImpl.m" -o "$out/pool.o"
xcrun clang++ -std=c++2b -O2 -mmacosx-version-min=13.0 \
  -isystem "$sdk/include" -isystem "$sdk/vendor/vendor/include" \
  Tools/HIDDriverProbe/main.cpp "$out/pool.o" -framework Foundation -o "$out/MaccerHIDDriverProbe"
echo "Built $out/MaccerHIDDriverProbe"
