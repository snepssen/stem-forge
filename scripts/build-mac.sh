#!/usr/bin/env bash
# Build "Stem Forge.app" from the SwiftPM products, as Voice Forge's build.sh
# does: swift build, then assemble the bundle by hand. arm64 first.
set -euo pipefail
cd "$(dirname "$0")/.."
CONF="${1:-release}"
swift build -c "$CONF" --product StemForgeMac
swift build -c "$CONF" --product sf-spike
BIN="$(swift build -c "$CONF" --show-bin-path)"
APP="build/Stem Forge.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/worker"
cp "$BIN/StemForgeMac" "$APP/Contents/MacOS/Stem Forge"
cp worker/stemforge_worker.py "$APP/Contents/Resources/worker/"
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
