#!/bin/bash
set -eu
cd "$(dirname "$0")"
[[ ${PHONE_ID:-} =~ ^[a-zA-Z0-9-]+$ ]] || { echo "Set PHONE_ID to the iPhone UDID" >&2; exit 1; }
prefix="$(brew --prefix)"
app="$HOME/Applications/Stardive 模型配置.app"
mkdir -p "$app/Contents/MacOS"
cat > "$app/Contents/Info.plist" <<PLIST
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.stardive.local.StardiveConfig</string>
<key>CFBundleExecutable</key><string>StardiveConfig</string>
<key>CFBundleName</key><string>Stardive 模型配置</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string>
<key>TargetPhone</key><string>${PHONE_ID:?}</string>
</dict></plist>
PLIST
swiftc -I "$prefix"/include -import-objc-header USB.h -L "$prefix"/lib -lusbmuxd-2.0 Client.swift Config.swift -o "$app/Contents/MacOS/StardiveConfig"
codesign --force -s - "$app"
