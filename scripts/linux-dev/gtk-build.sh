#!/usr/bin/env bash
# Development: copy the checkout into the running sf-gtk container (see
# run-gtk.sh) and build the GTK app there; prints only errors.
set -uo pipefail
docker exec sf-gtk bash -c '
  cd /work && tar -C /src --exclude=./.spike --exclude=./.build --exclude=./build --exclude=./worker/.venv --exclude=./.git -cf - . | tar -xf -
  swift build -c debug --product StemForgeGTK --scratch-path /build 2>&1 | grep -E "error:|Build complete" | sed -e "s/\x1b\[[0-9;]*m//g" | sort -u | head -40'
