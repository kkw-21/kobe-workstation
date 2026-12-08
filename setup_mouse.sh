#!/bin/zsh
# Run on BOTH Macs, after setup_receiver.sh / setup_sender.sh.
#
# Installs the mouse bridge: it reads a Logitech mouse's extra buttons directly
# and runs each button's action on whichever Mac has the pointer. Logi Options+
# is not used. See "Mouse buttons" in README.md.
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
/usr/bin/swiftc .build/mouse/main.swift mouse/hidpp.swift shared/peer_link.swift shared/actions.swift shared/accessory_router.swift -o .build/MouseBridge
/usr/bin/swiftc .build/tool/main.swift shared/peer_link.swift -o .build/WorkstationPeer
# A stable identifier keeps the Accessibility grant attached across rebuilds.
./shared/sign.sh com.kobe.workstation.mouse .build/MouseBridge

echo "==> Installing to $install_dir"
/bin/mkdir -p "$install_dir"
# Each binary arrives as a new file. Written over the copy that is running,
# macOS refuses to start it again (its signature no longer matches the file).
for binary in MouseBridge WorkstationPeer; do
  /bin/cp ".build/$binary" "$install_dir/$binary.new"
  /bin/mv -f "$install_dir/$binary.new" "$install_dir/$binary"
done
if [[ -f "$config_dir/mouse.conf" ]] && /usr/bin/grep -q -- '->' "$config_dir/mouse.conf"; then
  # The older table went through Options+ placeholder shortcuts.
  /bin/mv "$config_dir/mouse.conf" "$config_dir/mouse.conf.placeholders"
  echo "    old placeholder table kept as $config_dir/mouse.conf.placeholders"
fi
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
./shared/restart_agent.sh "$label" "$plist" MouseBridge

echo
echo "Mouse bridge installed."
echo
echo "Still needed on this Mac:"
echo "  1. System Settings > Privacy & Security > Accessibility: enable MouseBridge."
echo "  2. Quit Logi Options+ on the Mac the mouse is connected to. While it runs,"
echo "     the bridge leaves the mouse buttons to it."
echo
echo "Buttons: $config_dir/mouse.conf"
echo
echo "Log: $install_dir/mouse.log"
