#!/bin/zsh
# Run on the Mac that does NOT have the Bluetooth remote paired.
#
# Installs a background receiver that runs remote buttons forwarded by the
# other Mac. It never opens Bluetooth or HID, so it cannot take the remote
# away from the Mac it is paired with.
set -euo pipefail

repo_dir="${0:A:h}"
cd "$repo_dir"

install_dir="$HOME/Library/Application Support/KobeWorkstation"
config_dir="$HOME/.config/kobe-workstation"
peer_conf="$config_dir/peer.conf"
label="com.kobe.workstation.receiver"
host_name="$(/usr/sbin/scutil --get LocalHostName).local"

if /usr/bin/pgrep -x VN11BridgeRuntime >/dev/null 2>&1; then
  echo "error: VN11BridgeRuntime is running here, so this Mac owns the remote."
  echo "       Run ./setup_sender.sh on this Mac and ./setup_receiver.sh on the other one."
  exit 1
fi

echo "==> Building"
/bin/mkdir -p .build/vn11 .build/tool
/bin/cp vn11/vn11_bridge.swift .build/vn11/main.swift
/bin/cp shared/peer_tool.swift .build/tool/main.swift
/usr/bin/swiftc .build/vn11/main.swift shared/peer_link.swift shared/actions.swift shared/accessory_profile.swift shared/accessory_router.swift vn11/remote_dictation.swift vn11/dictation_delivery.swift shared/workstation_clipboard.swift -o .build/LovelyRemoteReceiver
/usr/bin/swiftc .build/tool/main.swift shared/peer_link.swift -o .build/WorkstationPeer
./shared/sign.sh com.kobe.workstation.receiver .build/LovelyRemoteReceiver

echo "==> Installing to $install_dir"
/bin/mkdir -p "$install_dir" "$config_dir"
/bin/cp .build/LovelyRemoteReceiver .build/WorkstationPeer "$install_dir/"
# The button actions call these helpers from the receiver's working directory.
/bin/cp vn11/focus_*.sh vn11/focus_*.swift vn11/open_*.sh vn11/toggle_claude_dictation.sh "$install_dir/"
/bin/chmod +x "$install_dir"/*.sh

if [[ -f "$peer_conf" ]] && /usr/bin/grep -q '^secret *= *[^ ]' "$peer_conf"; then
  echo "    keeping existing $peer_conf"
else
  umask 077
  {
    echo "role = receiver"
    echo "port = 47811"
    echo "secret = $(/usr/bin/openssl rand -hex 32)"
    echo "# cursor | session | hid - how this Mac decides it has the mouse"
    echo "activity = cursor"
  } > "$peer_conf"
  echo "    created $peer_conf with a new shared secret"
fi
/bin/chmod 600 "$peer_conf"

echo "==> Installing LaunchAgent $label"
plist="$HOME/Library/LaunchAgents/$label.plist"
/bin/mkdir -p "$HOME/Library/LaunchAgents"
/bin/cat > "$plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$label</string>
  <key>ProgramArguments</key><array><string>$install_dir/LovelyRemoteReceiver</string></array>
  <key>WorkingDirectory</key><string>$install_dir</string>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardErrorPath</key><string>$install_dir/receiver.log</string>
  <key>StandardOutPath</key><string>$install_dir/receiver.log</string>
</dict>
</plist>
PLIST
./shared/restart_agent.sh "$label" "$plist" LovelyRemoteReceiver

echo
echo "Receiver installed and running. This Mac is: $host_name"
echo
echo "Still needed:"
echo "  1. System Settings > Privacy & Security > Accessibility: enable LovelyRemoteReceiver."
echo "     Allow the Automation prompts the first time a button uses System Events."
echo "  2. On the Mac with the remote:  ./setup_sender.sh $host_name"
echo "     and paste the secret line's value from $peer_conf when asked."
echo
echo "Log: $install_dir/receiver.log"
