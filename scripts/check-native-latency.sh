#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ "$(id -u)" == 0 || "$#" != 2 ]]; then
  echo "Usage: $0 /path/to/rules.json baseline-git-ref (ordinary user only)" >&2
  exit 3
fi
out="$(mktemp -d "${TMPDIR:-/tmp}/maccer-native-latency.XXXXXXXX")"
trap 'rm -rf "$out"' EXIT
git archive "$2" Sources/MaccerCore | tar -xf - -C "$out"
swiftc -O -parse-as-library "$out"/Sources/MaccerCore/*.swift Tools/HIDPilotTests/NativeMatcherLatency.swift -o "$out/baseline"
swiftc -O -parse-as-library Sources/MaccerCore/*.swift Tools/HIDPilotTests/NativeMatcherLatency.swift -o "$out/current"
echo "Baseline ($2):"
"$out/baseline" "$1" | tee "$out/before"
echo "Current:"
"$out/current" "$1" | tee "$out/after"
grep '^Matched including warmup:' "$out/before" > "$out/reference"
grep '^Matched including warmup:' "$out/after" > "$out/result"
diff -u "$out/reference" "$out/result"
