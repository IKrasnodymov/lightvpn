#!/bin/zsh
# Builds build/LightVPN.app (menu bar icon + CLI in one binary). Needs only the Xcode Command Line Tools.
set -euo pipefail
cd "${0:A:h}/.."
app=build/LightVPN.app
rm -rf $app && mkdir -p $app/Contents/MacOS $app/Contents/Resources
swiftc -O -swift-version 5 -target arm64-apple-macos13 -framework AppKit Sources/*.swift -o $app/Contents/MacOS/lightvpn
cat > $app/Contents/Info.plist <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>com.lightvpn.menubar</string>
  <key>CFBundleName</key><string>LightVPN</string>
  <key>CFBundleExecutable</key><string>lightvpn</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$(git describe --tags --always 2>/dev/null || echo 0.1)</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
</dict></plist>
PL
codesign --force -s - $app >/dev/null 2>&1
ls -la $app/Contents/MacOS/lightvpn
