#!/bin/zsh
# Builds "X mode.app" and installs it into /Applications.
set -e
cd "$(dirname "$0")"
APP="build/X mode.app"
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc -swift-version 5 -O main.swift reviewer.swift parker.swift vpnlook.swift poster.swift camera.swift tasks.swift alarm.swift citrixwatch.swift taskalerts.swift tabwatch.swift -o "$APP/Contents/MacOS/XMode"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>X mode</string>
  <key>CFBundleDisplayName</key><string>X mode</string>
  <key>CFBundleIdentifier</key><string>com.thexssrat.xmode</string>
  <key>CFBundleExecutable</key><string>XMode</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
  <key>NSCameraUsageDescription</key><string>The X mode day tracker looks through the camera every few minutes to log whether you are at the desk. Frames are classified on this Mac and never saved.</string>
  <key>NSAppleEventsUsageDescription</key><string>X mode stores and closes your Chrome tabs when you enter a focus mode, and reopens them in Normal mode.</string>
</dict></plist>
PLIST
mkdir -p "$APP/Contents/Resources/poster" && cp poster/engine.py poster/post.py "$APP/Contents/Resources/poster/"
cp shortcuts/*.shortcut "$APP/Contents/Resources/" 2>/dev/null || true
codesign --force --sign - "$APP"
pkill -x XMode 2>/dev/null || true
rm -rf "/Applications/X mode.app"; cp -R "$APP" "/Applications/X mode.app"
echo "installed /Applications/X mode.app"
