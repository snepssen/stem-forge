#!/usr/bin/env bash
# Adds Stem Forge to your desktop's app list (for this user only), pointing
# at this folder. Run it again if you move the folder. Remove with --remove.
set -euo pipefail
HERE="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
DEST="${XDG_DATA_HOME:-$HOME/.local/share}/applications/net.snepssen.StemForge.desktop"
if [ "${1:-}" = --remove ]; then rm -f "$DEST"; echo "Removed $DEST"; exit 0; fi
mkdir -p "$(dirname "$DEST")"
sed -e "s|^Exec=.*|Exec=\"$HERE/stem-forge\"|" "$HERE/share/applications/net.snepssen.StemForge.desktop" >"$DEST"
command -v update-desktop-database >/dev/null && update-desktop-database -q "$(dirname "$DEST")" || true
echo "Added $DEST"
