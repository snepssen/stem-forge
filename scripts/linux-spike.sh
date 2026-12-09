#!/usr/bin/env bash
# Phase 0 on a real Linux machine (Steam Deck, Mint, ...): the measurement a
# container cannot make, because only a real desktop session gives the audio
# thread real-time priority (PipeWire/PulseAudio via rtkit).
#
# Needs: a Swift 6 toolchain (https://www.swift.org/install/linux/), python3,
# and for the window GTK4 + libadwaita dev packages. Plays nothing aloud
# unless you add --audible.
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release --product sf-spike
work="${TMPDIR:-/tmp}/stemforge-spike"
.build/release/sf-spike gen "$work/stems"
for i in 1 2 3; do
  echo "=== run $i ==="
  .build/release/sf-spike run "$work/stems" "$work/out$i" "$@"
done
echo "reports: $work/out*/report.json"
