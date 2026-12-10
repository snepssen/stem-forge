#!/usr/bin/env bash
# Development: restart the GTK app inside the running sf-gtk container
# (after gtk-build.sh), with the given app arguments.
set -uo pipefail
docker exec sf-gtk bash -c 'pkill -f /build/debug/StemForgeGTK; pgrep -f gtk4-broadwayd >/dev/null || (gtk4-broadwayd --port 8080 --address 0.0.0.0 :0 >/tmp/broadway.log 2>&1 &)' 
sleep 0.5
docker exec -d -e GDK_BACKEND=broadway -e BROADWAY_DISPLAY=:0 -e STEMFORGE_MODELS=/models \
  -e STEMFORGE_PYTHON=/opt/worker/.venv/bin/python -e STEMFORGE_WORKER=/work/worker/main.py -e XDG_DATA_HOME=/root/.local/share \
  sf-gtk bash -c "cd /work && /build/debug/StemForgeGTK $(printf '%q ' "$@") >/tmp/app.log 2>&1"
