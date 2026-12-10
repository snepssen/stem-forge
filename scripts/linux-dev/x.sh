#!/usr/bin/env bash
# Development: drive the GTK app on a virtual X display (Xvfb) inside the
# sf-gtk container, with exact input (xdotool) and real screenshots. More
# predictable than Broadway for clicking through the UI.
#
#   x.sh start [app args]     (re)start the app on :99
#   x.sh shot NAME            screenshot to .spike/linux-data/shots/NAME.png
#   x.sh click X Y [N]        click (N times) at X, Y
#   x.sh rclick X Y           right click
#   x.sh key COMBO            e.g. ctrl+z, space, Escape
#   x.sh type TEXT
#   x.sh scroll X Y up|down [N]
#   x.sh drag X1 Y1 X2 Y2
#   x.sh log                  the app's last log lines
set -uo pipefail
C=sf-gtk
D="docker exec -e DISPLAY=:99 $C"
cmd=${1:-}; shift || true
case "$cmd" in
  start)
    docker exec $C pkill -f /build/debug/StemForgeGTK
    if ! docker exec $C bash -c 'for p in $(pgrep -x Xvfb); do [ "$(ps -o stat= -p $p)" != Z ] && exit 0; done; exit 1'; then
      docker exec -d $C bash -c 'Xvfb :99 -screen 0 1280x860x24 -nolisten tcp >/tmp/xvfb.log 2>&1'
      sleep 1
    fi
    args=$(printf '%q ' "$@")
    docker exec -d -e DISPLAY=:99 -e GDK_BACKEND=x11 -e GSK_RENDERER=cairo -e STEMFORGE_MODELS=/models \
      -e STEMFORGE_PYTHON=/opt/worker/.venv/bin/python -e STEMFORGE_WORKER=/work/worker/main.py \
      -e XDG_DATA_HOME=/root/.local/share -e STEMFORGE_SNAPSHOT=/data/shots $C \
      bash -c "cd /work && /build/debug/StemForgeGTK $args >/tmp/app.log 2>&1"
    ;;
  shot) docker exec $C mkdir -p /data/shots; $D import -window root "/data/shots/${1:-x}.png" ;;
  click) $D xdotool mousemove "$1" "$2" click --repeat "${3:-1}" --delay 120 1 ;;
  rclick) $D xdotool mousemove "$1" "$2" click 3 ;;
  key) $D xdotool key "$1" ;;
  type) $D xdotool type --delay 30 "$1" ;;
  scroll) b=5; [ "$3" = up ] && b=4; $D xdotool mousemove "$1" "$2" click --repeat "${4:-3}" --delay 40 $b ;;
  drag) $D xdotool mousemove "$1" "$2" mousedown 1 mousemove --sync $(( ($1+$3)/2 )) $(( ($2+$4)/2 )) mousemove --sync "$3" "$4" mouseup 1 ;;
  log) docker exec $C bash -c 'grep -v "Broken accounting\|^$" /tmp/app.log | tail -20' ;;
  *) sed -n 2,17p "$0"; exit 1 ;;
esac
