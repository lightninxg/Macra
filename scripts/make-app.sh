#!/bin/sh
# Builds Macra.app in the project folder (release build, signed for local use).
set -e
cd "$(dirname "$0")/.."
swift build -c release --product Macra
APP=Macra.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp .build/release/Macra "$APP/Contents/MacOS/Macra"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>Macra</string>
    <key>CFBundleIdentifier</key><string>local.macra.app</string>
    <key>CFBundleName</key><string>Macra</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>0.1.2</string>
    <key>CFBundleVersion</key><string>3</string>
    <key>LSMinimumSystemVersion</key><string>26.0</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSCameraUsageDescription</key><string>Macra shows the picture from your capture card.</string>
    <key>NSMicrophoneUsageDescription</key><string>Macra plays the sound from your capture card.</string>
    <key>NSAudioCaptureUsageDescription</key><string>Macra records the game's sound when you press Record.</string>
</dict>
</plist>
PLIST
codesign --force --sign - "$APP"
echo "Built $(pwd)/$APP"
