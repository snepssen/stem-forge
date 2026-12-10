#!/usr/bin/env bash
# Builds the worker's Python environment from the hashed lockfile for this
# platform. This is a setup step that fetches packages; the app itself never
# installs anything, and goes online only for the user's own model download
# and the model-list check (D15).
#
#   scripts/setup-worker.sh              worker/.venv, for a checkout
#   scripts/setup-worker.sh --into DIR   anywhere else (the installers use the
#                                        app's data folder; the app looks there)
#
# UV=/path/to/uv picks the uv to use; otherwise uv from PATH, otherwise a
# Python 3.12 already on the system. If DIR already holds an environment built
# from the same lockfile, nothing is downloaded.
#
# Linux uses PyTorch's CPU-only build: the default PyPI wheels pull in NVIDIA's
# CUDA runtime, which is not under a permissive licence.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
DEST="$HERE/../worker/.venv"
if [ "${1:-}" = --into ]; then
  [ -n "${2:-}" ] || { echo "usage: setup-worker.sh [--into DIR]"; exit 2; }
  mkdir -p "$2"; DEST="$(cd "$2" && pwd)"
fi
cd "$HERE/../worker"
case "$(uname -s)-$(uname -m)" in
  Darwin-*)        LOCK=requirements.lock ;;
  Linux-aarch64)   LOCK=requirements-linux-aarch64.lock ;;
  Linux-x86_64)    LOCK=requirements-linux-x86_64.lock ;;
  *) echo "no lockfile for $(uname -s)-$(uname -m)"; exit 1 ;;
esac
STAMP="$DEST/.stemforge-lock"
WANT="$(cksum < "$LOCK" | awk '{print $1}')-$(uname -m)"
if [ -x "$DEST/bin/python" ] && [ "$(cat "$STAMP" 2>/dev/null)" = "$WANT" ]; then
  echo "The worker's environment is already current: $DEST"
  exit 0
fi
INDEX=(--index-url https://pypi.org/simple)
[[ "$LOCK" == *linux* ]] && INDEX=(--index-url https://download.pytorch.org/whl/cpu --extra-index-url https://pypi.org/simple)
UV="${UV:-$(command -v uv || true)}"
rm -rf "$DEST"
if [ -n "$UV" ]; then
  "$UV" venv -q --python 3.12 "$DEST"
  "$UV" pip install --python "$DEST/bin/python" --require-hashes "${INDEX[@]}" --index-strategy unsafe-best-match -r "$LOCK"
else
  # The lockfiles are resolved for Python 3.12.
  PY=$(command -v python3.12 || true)
  [ -z "$PY" ] && python3 -c 'import sys; sys.exit(sys.version_info[:2] != (3, 12))' 2>/dev/null && PY=$(command -v python3)
  if [ -z "$PY" ]; then
    echo "The worker needs Python 3.12. Install uv (https://docs.astral.sh/uv/), which fetches it, or Python 3.12, then run this again."
    exit 1
  fi
  "$PY" -m venv "$DEST"
  "$DEST/bin/pip" install --no-cache-dir --require-hashes "${INDEX[@]}" -r "$LOCK"
fi
"$DEST/bin/python" -E -s -c "import torch, numpy, scipy; print('torch', torch.__version__, 'mps', torch.backends.mps.is_available())"
echo "$WANT" > "$STAMP"
