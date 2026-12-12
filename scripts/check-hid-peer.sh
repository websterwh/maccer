#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ "$(id -u)" == 0 ]]; then
  echo "Run this synthetic test without sudo." >&2
  exit 3
fi
out="$(mktemp -d "${TMPDIR:-/tmp}/maccer-peer-smoke.XXXXXXXX")"
trap 'rm -rf "$out"' EXIT
# Compile the production identity class without the privileged helper entry.
swiftc -parse-as-library -o "$out/check" Tools/HIDPilot/BrokerPeerAuthority.swift Tests/HIDPilot/BrokerPeerAuthoritySmoke.swift
set +e
"$out/check"
status=$?
set -e
if [[ "$status" == 77 ]]; then
  echo "SKIP: this process has no eligible user audit session; run on a logged-in Mac."
  exit 0
fi
exit "$status"
