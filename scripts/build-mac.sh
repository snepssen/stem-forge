#!/usr/bin/env bash
# Build "Stem Forge.app" from the SwiftPM products, as Voice Forge's build.sh
# does: swift build, then assemble the bundle by hand. Apple Silicon.
#
#   scripts/build-mac.sh [release|debug]   for this checkout: the worker runs in worker/.venv
#   scripts/build-mac.sh release --dist    for a release: build/Stem-Forge-macOS.zip; the
#                                          installer builds the worker's environment beside
#                                          the models from the lockfile inside the app
set -euo pipefail
cd "$(dirname "$0")/.."
CONF="${1:-release}"
DIST=false; [ "${2:-}" = --dist ] && DIST=true
swift build -c "$CONF" --product StemForgeMac
swift build -c "$CONF" --product sf-spike
swift build -c "$CONF" --product stemforge
BIN="$(swift build -c "$CONF" --show-bin-path)"
APP="build/Stem Forge.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/worker"
cp "$BIN/StemForgeMac" "$APP/Contents/MacOS/Stem Forge"
cp packaging/icon/AppIcon.icns "$APP/Contents/Resources/"
cp worker/main.py "$APP/Contents/Resources/worker/"
rsync -a --exclude __pycache__ worker/stemforge_worker "$APP/Contents/Resources/worker/"
if $DIST; then
  # The same layout as a checkout (scripts/ beside worker/), so the bundled
  # setup-worker.sh finds its lockfile: the installer runs it with --into.
  mkdir -p "$APP/Contents/Resources/scripts"
  cp scripts/setup-worker.sh "$APP/Contents/Resources/scripts/"
  cp worker/requirements.lock "$APP/Contents/Resources/worker/"
else
  # A development build: the worker runs in this checkout's pinned environment.
  [ -x worker/.venv/bin/python ] || { echo "run scripts/setup-worker.sh first"; exit 1; }
  ln -s "$PWD/worker/.venv" "$APP/Contents/Resources/worker/.venv"
fi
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
  <key>CFBundleIconFile</key><string>AppIcon</string>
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
if $DIST; then
  rm -f build/Stem-Forge-macOS.zip
  ditto -c -k --keepParent "$APP" build/Stem-Forge-macOS.zip
  ls -lh build/Stem-Forge-macOS.zip
fi
