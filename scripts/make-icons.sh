#!/usr/bin/env bash
# Renders packaging/icon/stem-forge.svg into the files the builds use:
# AppIcon.icns for the Mac app and a 256 px PNG for Linux (which also gets the
# SVG). The outputs are committed, so the builds need none of these tools.
# Needs Google Chrome (headless, for the SVG) and ImageMagick; iconutil is macOS's.
set -euo pipefail
cd "$(dirname "$0")/../packaging/icon"
CHROME="${CHROME:-/Applications/Google Chrome.app/Contents/MacOS/Google Chrome}"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
"$CHROME" --headless --disable-gpu --hide-scrollbars --default-background-color=00000000 \
  --window-size=1024,1024 --screenshot="$T/1024.png" "file://$PWD/stem-forge.svg" 2>/dev/null
mkdir "$T/AppIcon.iconset"
for s in 16 32 128 256 512; do
  magick "$T/1024.png" -filter Lanczos -resize ${s}x${s} "$T/AppIcon.iconset/icon_${s}x${s}.png"
  magick "$T/1024.png" -filter Lanczos -resize $((s*2))x$((s*2)) "$T/AppIcon.iconset/icon_${s}x${s}@2x.png"
done
iconutil -c icns -o AppIcon.icns "$T/AppIcon.iconset"
magick "$T/1024.png" -filter Lanczos -resize 256x256 -strip stem-forge-256.png
ls -l AppIcon.icns stem-forge-256.png
