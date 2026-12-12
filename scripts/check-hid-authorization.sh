#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ "$(id -u)" == 0 ]]; then
  echo "Run only as the logged-in GUI user; never sudo." >&2
  exit 3
fi
# A clean runner has never launched the GUI, which normally creates
# the permit parent. Never replace, chmod or remove an existing directory.
support="$HOME/Library/Application Support/Maccer"
if [[ ! -d "$support" ]]; then
  (umask 077; mkdir -p "$support")
fi
swift build --target MaccerUserActions
bin="$(swift build --show-bin-path)"
out="$(mktemp -d "${TMPDIR:-/tmp}/maccer-authorization-smoke.XXXXXXXX")"
trap 'rm -rf "$out"' EXIT
swiftc -I "$bin" -I "$bin/Modules" -o "$out/check" \
  "$bin"/MaccerCore.build/*.swift.o "$bin"/MaccerUserActions.build/*.swift.o \
  Sources/Maccer/HIDBackendLock.swift Sources/Maccer/HIDSessionPermit.swift \
  Sources/Maccer/HIDUserActionBroker.swift Sources/Maccer/GuardedFinderAction.swift Tools/HIDPilotTests/AuthorizationSmoke.swift
"$out/check"
swiftc -I "$bin" -I "$bin/Modules" -o "$out/lifecycle" \
  "$bin"/MaccerCore.build/*.swift.o \
  Sources/Maccer/HIDBackendLock.swift Sources/Maccer/HIDSessionPermit.swift \
  Tests/HIDPilot/PermitLifecycleSmoke.swift
"$out/lifecycle"
