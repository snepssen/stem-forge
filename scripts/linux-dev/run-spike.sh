#!/usr/bin/env bash
# Inside the container: build, test, then run the spike three ways.
#   1. sf-spike against PulseAudio (null sink): a real audio server's clock
#   2. sf-spike against miniaudio's null device
#   3. the GTK window under xvfb, running the spike itself and quitting
set -euo pipefail
# Build from a copy on the container's own case-sensitive filesystem, as a
# real Linux checkout would be (the mount from macOS is case-insensitive).
# Source only: .spike holds gigabytes of models and projects.
rm -rf /tmp/src && mkdir -p /tmp/src
tar -C /src --exclude=./.spike --exclude=./.build --exclude=./build --exclude=./worker/.venv --exclude=./.git -cf - . | tar -C /tmp/src -xf -
cd /tmp/src
STEMS="$1"; OUT="$2"
SCRATCH=/tmp/sfbuild
swift build -c release --scratch-path "$SCRATCH" 2>&1 | grep -E "error|warning: |Compiling|Build complete" | grep -v "^.*Compiling" || true
swift test --scratch-path "$SCRATCH" 2>&1 | grep -E "passed after|failed|issue" || true
BIN="$SCRATCH/release"
export STEMFORGE_WORKER=/tmp/src/worker/main.py

pulseaudio -D --exit-idle-time=-1 --system=false -n \
  --load="module-null-sink sink_name=spike rate=48000 channels=2" \
  --load="module-native-protocol-unix" 2>/dev/null
sleep 1
pactl set-default-sink spike || true
echo "=== 1. PulseAudio (null sink) ==="
"$BIN/sf-spike" run "$STEMS" "$OUT/pulse" || echo "exit $?"
echo "=== 2. miniaudio null device ==="
"$BIN/sf-spike" run "$STEMS" "$OUT/null" --null-device || echo "exit $?"
echo "=== 3. GTK window under xvfb ==="
xvfb-run -a "$BIN/StemForgeGTK" --spike "$STEMS" "$OUT/gtk" | grep -E "live:|null|worker|SHA|PASS|FAIL|failed" || echo "exit $?"
