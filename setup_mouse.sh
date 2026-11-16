#!/bin/zsh
# Run on BOTH Macs, after setup_receiver.sh / setup_sender.sh.
#
# Installs the mouse bridge: Logi Options+ sends a placeholder shortcut for
# each custom button, and the bridge runs the real action on whichever Mac has
# the pointer. See "Mouse buttons" in README.md.
set -euo pipefail

repo_dir="${0:A:h}"
cd "$repo_dir"

install_dir="$HOME/Library/Application Support/KobeWorkstation"
config_dir="$HOME/.config/kobe-workstation"
label="com.kobe.workstation.mouse"

if [[ ! -f "$config_dir/peer.conf" ]]; then
  echo "error: $config_dir/peer.conf not found."
  echo "       Run ./setup_receiver.sh or ./setup_sender.sh on this Mac first."
  exit 1
fi

echo "==> Building"
/bin/mkdir -p .build/mouse .build/tool
/bin/cp mouse/mouse_bridge.swift .build/mouse/main.swift
/bin/cp shared/peer_tool.swift .build/tool/main.swift
/usr/bin/swiftc .build/mouse/main.swift shared/peer_link.swift shared/actions.swift -o .build/MouseBridge
/usr/bin/swiftc .build/tool/main.swift shared/peer_link.swift -o .build/WorkstationPeer
# A stable identifier keeps the Accessibility grant attached across rebuilds.
/usr/bin/codesign --force --sign - --identifier com.kobe.workstation.mouse .build/MouseBridge

echo "==> Installing to $install_dir"
/bin/mkdir -p "$install_dir"
/bin/cp .build/MouseBridge .build/WorkstationPeer "$install_dir/"
if [[ ! -f "$config_dir/mouse.conf" ]]; then
  /bin/cp config/mouse.default.conf "$config_dir/mouse.conf"
  echo "    installed default buttons: $config_dir/mouse.conf"
else
  echo "    keeping existing $config_dir/mouse.conf"
fi

echo "==> Installing LaunchAgent $label"
plist="$HOME/Library/LaunchAgents/$label.plist"
/bin/mkdir -p "$HOME/Library/LaunchAgents"
/bin/cat > "$plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$label</string>
  <key>ProgramArguments</key><array><string>$install_dir/MouseBridge</string></array>
  <key>WorkingDirectory</key><string>$install_dir</string>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardErrorPath</key><string>$install_dir/mouse.log</string>
  <key>StandardOutPath</key><string>$install_dir/mouse.log</string>
</dict>
</plist>
PLIST
domain="gui/$(/usr/bin/id -u)"
/bin/launchctl bootout "$domain/$label" 2>/dev/null || true
/bin/launchctl bootstrap "$domain" "$plist"
/bin/launchctl kickstart -k "$domain/$label"

echo
echo "Mouse bridge installed."
echo
echo "Still needed on this Mac:"
echo "  1. System Settings > Privacy & Security > Accessibility: enable MouseBridge."
echo "  2. In Logi Options+ here, set each custom button to \"Keyboard shortcut\""
echo "     and record the placeholder listed for it in $config_dir/mouse.conf"
echo "     (do this on every Mac the mouse is ever connected to directly)."
echo
echo "Log: $install_dir/mouse.log"
