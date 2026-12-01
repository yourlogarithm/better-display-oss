#!/bin/sh
# Builds build/BetterDisplayOSS.app, signed with your Apple Development identity if present.
set -e
cd "$(dirname "$0")"
APP=build/BetterDisplayOSS.app/Contents
mkdir -p "$APP/MacOS"
swiftc -O main.swift -o "$APP/MacOS/BetterDisplayOSS"
# App icon: rasterize icon.svg into an iconset, then pack it as AppIcon.icns.
SET=build/AppIcon.iconset
mkdir -p "$SET" "$APP/Resources"
for s in 16 32 128 256 512; do
  sips -s format png -z $s $s icon.svg --out "$SET/icon_${s}x${s}.png" >/dev/null
  sips -s format png -z $((s*2)) $((s*2)) icon.svg --out "$SET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$SET" -o "$APP/Resources/AppIcon.icns"
cat > "$APP/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>local.betterdisplayoss</string>
  <key>CFBundleName</key><string>BetterDisplayOSS</string>
  <key>CFBundleExecutable</key><string>BetterDisplayOSS</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1</string>
  <key>LSUIElement</key><true/>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
</dict></plist>
EOF
# A real identity keeps the Accessibility grant across rebuilds; ad-hoc (-) loses it every build.
SIGN_ID=${SIGN_ID:-$(security find-identity -v -p codesigning | awk '/Apple Development/ {print $2; exit}')}
codesign --force --sign "${SIGN_ID:--}" build/BetterDisplayOSS.app
echo "built build/BetterDisplayOSS.app"
