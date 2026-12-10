#!/usr/bin/env bash
# Development: runs the GTK app in the Linux dev container with GTK's Broadway
# backend, so the window shows at http://127.0.0.1:8080 in a browser on the
# Mac. The checkout is mounted read-only and copied in; builds are cached in a
# Docker volume. Usage:
#   scripts/linux-dev/run-gtk.sh [DATA_DIR] [-- app arguments]
# DATA_DIR (optional) is mounted at /data, read-write: give it copies of
# projects, not your originals. The model store is mounted read-only.
set -euo pipefail
cd "$(dirname "$0")/../.."
DATA="${1:-}"; shift || true
[ "${1:-}" = "--" ] && shift
MODELS="${STEMFORGE_MODELS_HOST:-$HOME/Library/Application Support/Stem Forge/models}"
docker rm -f sf-gtk >/dev/null 2>&1 || true
docker volume create sf-build >/dev/null
args=(-d --name sf-gtk -p 127.0.0.1:8080:8080 -v "$PWD":/src:ro -v sf-build:/build)
[ -n "$DATA" ] && args+=(-v "$DATA":/data)
[ -d "$MODELS" ] && args+=(-v "$MODELS":/models:ro)
docker run "${args[@]}" stemforge-linux-dev sleep infinity >/dev/null
docker exec sf-gtk bash -c '
  mkdir -p /work && cd /work
  tar -C /src --exclude=./.spike --exclude=./.build --exclude=./build --exclude=./worker/.venv --exclude=./.git -cf - . | tar -xf -
  swift build -c debug --product StemForgeGTK --scratch-path /build 2>&1 | grep -E "error|Build complete" '
docker exec -d sf-gtk bash -c 'gtk4-broadwayd --port 8080 --address 0.0.0.0 :0 >/tmp/broadway.log 2>&1'
sleep 1
docker exec -d -e GDK_BACKEND=broadway -e BROADWAY_DISPLAY=:0 -e STEMFORGE_MODELS=/models \
  -e STEMFORGE_PYTHON=/opt/worker/.venv/bin/python -e STEMFORGE_WORKER=/work/worker/main.py \
  sf-gtk bash -c "cd /work && /build/debug/StemForgeGTK $(printf '%q ' "$@") >/tmp/app.log 2>&1"
echo "window: http://127.0.0.1:8080   (log: docker exec sf-gtk cat /tmp/app.log)"
