#!/usr/bin/env bash
# Build "Stem Forge.app" from the SwiftPM products, as Voice Forge's build.sh
# does: swift build, then assemble the bundle by hand. arm64 first.
set -euo pipefail
cd "$(dirname "$0")/.."
CONF="${1:-release}"
swift build -c "$CONF" --product StemForgeMac
swift build -c "$CONF" --product sf-spike
swift build -c "$CONF" --product stemforge
BIN="$(swift build -c "$CONF" --show-bin-path)"
APP="build/Stem Forge.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/worker"
cp "$BIN/StemForgeMac" "$APP/Contents/MacOS/Stem Forge"
cp worker/main.py "$APP/Contents/Resources/worker/"
rsync -a --exclude __pycache__ worker/stemforge_worker "$APP/Contents/Resources/worker/"
# Phase 1 dev build: the worker runs in this checkout's pinned environment.
# Shipping a self-contained Python runtime is a packaging decision for later.
[ -x worker/.venv/bin/python ] || { echo "run scripts/setup-worker.sh first"; exit 1; }
ln -s "$PWD/worker/.venv" "$APP/Contents/Resources/worker/.venv"
cp "$BIN/stemforge" "$APP/Contents/MacOS/stemforge"
# SwiftPM resources (the loudness profiles), where Bundle.module looks in an app
cp -R "$BIN/StemForge_StemForgeKit.bundle" "$APP/Contents/Resources/"
VERSION="$(cat VERSION)"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Stem Forge</string>
  <key>CFBundleDisplayName</key><string>Stem Forge</string>
  <key>CFBundleIdentifier</key><string>net.snepssen.StemForge</string>
  <key>CFBundleExecutable</key><string>Stem Forge</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleVersion</key><string>${VERSION}</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
</dict></plist>
PLIST
codesign --force --sign - "$APP" >/dev/null
lipo -archs "$APP/Contents/MacOS/Stem Forge"
echo "built $APP"
