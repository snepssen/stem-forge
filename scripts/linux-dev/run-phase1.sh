#!/usr/bin/env bash
# Inside the container: build, run the tests, then Phase 1 on real material.
#   /stems   Suno stem folders (read-only)       /mixes   the songs (read-only)
#   /models  the model store (read-only)         /out     projects are written here
set -euo pipefail
# Source only: .spike holds gigabytes of models and projects.
rm -rf /tmp/src && mkdir -p /tmp/src
tar -C /src --exclude=./.spike --exclude=./.build --exclude=./build --exclude=./worker/.venv --exclude=./.git -cf - . | tar -C /tmp/src -xf -
cd /tmp/src
SCRATCH=/tmp/sfbuild
export STEMFORGE_PYTHON=/opt/worker/.venv/bin/python STEMFORGE_WORKER=/tmp/src/worker/main.py STEMFORGE_MODELS=/models
swift build -c release --scratch-path "$SCRATCH" 2>&1 | grep -E "error|warning: |Build complete" || true
swift test --scratch-path "$SCRATCH" 2>&1 | grep -E "passed after|failed|issue|skipped" || true
BIN="$SCRATCH/release"
echo "=== models"
"$BIN/stemforge" models | grep -E "^[✓·]"
for song in "Cattle on the Loose" "O Come, Save Me"; do
  echo "=== mode B, CLI: $song"
  "$BIN/stemforge" build "/stems/$song Stems" --original "/mixes/$song.wav" --projects /out 2>/dev/null | grep -E "Null test|took" || echo "exit $?"
done
echo "=== mode B, GTK window under xvfb: Now or Later (stems only)"
xvfb-run -a "$BIN/StemForgeGTK" --build "/stems/Now or Later Stems" --projects /out 2>/dev/null | grep -E "^NULL|^FAILED|dropped|merged" || echo "exit $?"
echo "=== mode A, CPU: 30 s excerpt, MDX23C + HT-Demucs"
time "$BIN/stemforge" build /out/excerpt/excerpt.wav --vocals-model mdx23c-instvoc-hq --device cpu --projects /out 2>/dev/null | grep -vE "\(by name\)|by content" || echo "exit $?"
echo "=== same again: the cache must make it skip separation"
"$BIN/stemforge" build /out/excerpt/excerpt.wav --vocals-model mdx23c-instvoc-hq --device cpu --projects /out 2>/dev/null | grep -E "cache|Null test|took" || echo "exit $?"
