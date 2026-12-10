#!/usr/bin/env bash
# Adds Stem Forge to your desktop's app list (for this user only), pointing
# at this folder. Run it again if you move the folder. Remove with --remove.
set -euo pipefail
HERE="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
DATA="${XDG_DATA_HOME:-$HOME/.local/share}"
DEST="$DATA/applications/net.snepssen.StemForge.desktop"
ICONS=(icons/hicolor/scalable/apps/net.snepssen.StemForge.svg icons/hicolor/256x256/apps/net.snepssen.StemForge.png)
if [ "${1:-}" = --remove ]; then
  rm -f "$DEST"; for i in "${ICONS[@]}"; do rm -f "$DATA/$i"; done
  echo "Removed $DEST and its icon"; exit 0
fi
mkdir -p "$(dirname "$DEST")"
for i in "${ICONS[@]}"; do mkdir -p "$DATA/$(dirname "$i")"; cp "$HERE/share/$i" "$DATA/$i"; done
command -v gtk-update-icon-cache >/dev/null && gtk-update-icon-cache -q -t "$DATA/icons/hicolor" 2>/dev/null || true
sed -e "s|^Exec=.*|Exec=\"$HERE/stem-forge\"|" "$HERE/share/applications/net.snepssen.StemForge.desktop" >"$DEST"
command -v update-desktop-database >/dev/null && update-desktop-database -q "$(dirname "$DEST")" || true
echo "Added $DEST"
