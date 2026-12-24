#!/bin/zsh
set -eu
cd "${0:A:h}"
APP="$PWD/dist/OpenAI Usage Monitor.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" .build/module-cache
./build-icons.sh
cp assets/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
swiftc -O -target arm64-apple-macosx13.0 -module-cache-path "$PWD/.build/module-cache" -framework Cocoa -lsqlite3 UsageMonitor.swift -o "$APP/Contents/MacOS/UsageMonitor"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>UsageMonitor</string>
<key>CFBundleIdentifier</key><string>local.kashima.openai-usage-monitor</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundleName</key><string>OpenAI Usage Monitor</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.7.1</string>
<key>LSMinimumSystemVersion</key><string>13.0</string>
<key>LSUIElement</key><true/>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
codesign --force --sign - "$APP"
"$APP/Contents/MacOS/UsageMonitor" --self-test
printf '%s\n' "$APP"
