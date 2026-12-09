#!/usr/bin/env bash
# Developer setup: build the worker's Python environment (worker/.venv) from
# the hashed lockfile for this platform. This is a build step that fetches
# packages; the app itself never installs anything and never touches the
# network except for the user's explicit "download model" action.
#
# Linux uses PyTorch's CPU-only build: the default PyPI wheels pull in NVIDIA's
# CUDA runtime, which is not under a permissive licence.
set -euo pipefail
cd "$(dirname "$0")/../worker"
case "$(uname -s)-$(uname -m)" in
  Darwin-*)        LOCK=requirements.lock ;;
  Linux-aarch64)   LOCK=requirements-linux-aarch64.lock ;;
  Linux-x86_64)    LOCK=requirements-linux-x86_64.lock ;;
  *) echo "no lockfile for $(uname -s)-$(uname -m)"; exit 1 ;;
esac
INDEX=(--index-url https://pypi.org/simple)
[[ "$LOCK" == *linux* ]] && INDEX=(--index-url https://download.pytorch.org/whl/cpu --extra-index-url https://pypi.org/simple)
if command -v uv >/dev/null; then
  uv venv --python 3.12 .venv
  uv pip install --python .venv/bin/python --require-hashes "${INDEX[@]}" --index-strategy unsafe-best-match -r "$LOCK"
else
  python3 -m venv .venv
  .venv/bin/pip install --no-cache-dir --require-hashes "${INDEX[@]}" -r "$LOCK"
fi
.venv/bin/python -E -s -c "import torch, numpy, scipy; print('torch', torch.__version__, 'mps', torch.backends.mps.is_available())"
