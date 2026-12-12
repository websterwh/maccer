#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ "$(id -u)" == 0 || "$#" != 1 ]]; then
  echo "Run as an ordinary user with one native rules document." >&2
  exit 3
fi
out="$(mktemp -d "${TMPDIR:-/tmp}/maccer-rule-replay.XXXXXXXX")"
trap 'rm -rf "$out"' EXIT
swiftc -O -parse-as-library Sources/MaccerCore/*.swift Tests/MaccerCoreTests/Reference/*.swift Tools/Validation/RuleReplaySmoke.swift -o "$out/replay"
"$out/replay" "$1"
