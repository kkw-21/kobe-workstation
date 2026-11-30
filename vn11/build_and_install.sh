#!/bin/zsh
set -euo pipefail

script_dir="${0:A:h}"
cd "$script_dir"
runtime_dir="$HOME/Library/Application Support/VN11Bridge"
runtime_binary="VN11BridgeRuntime"
codesign_identity="${VN11_CODESIGN_IDENTITY:-}"

if [[ -z "$codesign_identity" ]]; then
  codesign_identity="$(/usr/bin/security find-identity -v -p codesigning 2>/dev/null | /usr/bin/awk -F\" '/Apple Development:/ { print $2; exit }')"
fi

if [[ -z "$codesign_identity" ]]; then
  codesign_identity="$(/usr/bin/security find-identity -v -p codesigning 2>/dev/null | /usr/bin/awk -F\" '/Developer ID Application:/ { print $2; exit }')"
fi

if [[ -z "$codesign_identity" ]]; then
  codesign_identity="-"
fi

# The bridge has top-level code, so it must be the file named main.swift when
# compiled together with the shared peer link.
/bin/mkdir -p .build
/bin/cp vn11_bridge.swift .build/main.swift
/usr/bin/swiftc .build/main.swift ../shared/peer_link.swift ../shared/actions.swift ../shared/accessory_profile.swift ../shared/accessory_router.swift remote_dictation.swift dictation_delivery.swift ../shared/workstation_clipboard.swift -o "$runtime_binary"
/usr/bin/swiftc VN11BridgeMenu.swift -o VN11BridgeMenu
/usr/bin/swiftc vn11_connect.swift -o VN11Connect
/usr/bin/codesign --force --sign "$codesign_identity" --identifier com.kobe.vn11-bridge-runtime "$script_dir/$runtime_binary"
/bin/chmod +x start_vn11_bridge.sh reconnect_vn11.sh stop_vn11_bridge.sh install_launch_agent.sh run_vn11_bridge_forever.sh

/bin/mkdir -p "$runtime_dir"
/bin/rm -f "$runtime_dir/vn11_bridge" "$script_dir/vn11_bridge" 2>/dev/null || true
/bin/cp \
  "$runtime_binary" \
  VN11Connect \
  run_vn11_bridge_forever.sh \
  start_vn11_bridge.sh \
  reconnect_vn11.sh \
  stop_vn11_bridge.sh \
  install_launch_agent.sh \
  focus_codex.sh \
  focus_codex_prompt.swift \
  focus_claude_desktop.sh \
  focus_claude_prompt.swift \
  open_claude.sh \
  open_gemini.sh \
  toggle_claude_dictation.sh \
  open_slack_channel.sh \
  open_reframed.sh \
  open_youtube_function.sh \
  com.kobe.vn11-bridge.plist \
  "$runtime_dir/"
/bin/chmod +x "$runtime_dir/$runtime_binary" "$runtime_dir/VN11Connect" "$runtime_dir"/*.sh

config_dir="$HOME/.config/vn11-bridge"
/bin/mkdir -p "$config_dir"
/usr/bin/printf '%s\n' "$runtime_dir" > "$config_dir/workdir"
if [[ ! -f "$config_dir/ok_mode" ]]; then
  /usr/bin/printf '%s\n' "typeless" > "$config_dir/ok_mode"
fi

app_dir="$HOME/Applications/Lovely Remote.app"
legacy_app_dir="$HOME/Applications/VN11 Bridge Menu.app"
# Keep the existing app directory identity when migrating the display name.
if [[ -d "$legacy_app_dir" && ! -e "$app_dir" ]]; then
  /bin/mv "$legacy_app_dir" "$app_dir"
fi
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
  <string>Lovely Remote</string>
  <key>CFBundleDisplayName</key>
  <string>Lovely Remote</string>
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

/usr/bin/codesign --force --deep --sign "$codesign_identity" "$app_dir"
"$runtime_dir/install_launch_agent.sh"

echo "Built $runtime_binary and installed $app_dir"
echo "Codesigned with: $codesign_identity"
echo "Workdir saved to $config_dir/workdir"
echo "Runtime installed to $runtime_dir"
