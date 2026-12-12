#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $(id -u) != 0 && $# == 1 ]] || exit 3
swift build --target MaccerCore
bin="$(swift build --show-bin-path)"
out="$(mktemp -d "${TMPDIR:-/tmp}/maccer-native-routing.XXXXXXXX")"
trap 'rm -rf "$out"' EXIT
swiftc -D MACCER_OFFLINE_FIXTURE -I "$bin" -I "$bin/Modules" -o "$out/check" \
 "$bin"/MaccerCore.build/*.swift.o Sources/Maccer/EventTap.swift Tools/HIDPilotTests/NativeRouting.swift
"$out/check" "$1"
