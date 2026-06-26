#!/bin/zsh
set -euo pipefail

script_dir="${0:A:h}"
cd "$script_dir"

/usr/bin/swiftc vn11_bridge.swift -o vn11_bridge
/usr/bin/swiftc VN11BridgeMenu.swift -o VN11BridgeMenu

config_dir="$HOME/.config/vn11-bridge"
/bin/mkdir -p "$config_dir"
/usr/bin/printf '%s\n' "$script_dir" > "$config_dir/workdir"

app_dir="$HOME/Applications/VN11 Bridge Menu.app"
/bin/mkdir -p "$app_dir/Contents/MacOS"
/bin/cp VN11BridgeMenu "$app_dir/Contents/MacOS/VN11BridgeMenu"
/bin/chmod +x "$app_dir/Contents/MacOS/VN11BridgeMenu"

/bin/cat > "$app_dir/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
  "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key>
  <string>VN11BridgeMenu</string>
  <key>CFBundleIdentifier</key>
  <string>com.kobe.vn11-bridge-menu</string>
  <key>CFBundleName</key>
  <string>VN11 Bridge Menu</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>1.0</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSUIElement</key>
  <true/>
</dict>
</plist>
PLIST

/usr/bin/codesign --force --deep --sign - "$app_dir"

echo "Built vn11_bridge and installed $app_dir"
echo "Workdir saved to $config_dir/workdir"
