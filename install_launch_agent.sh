#!/bin/zsh
set -euo pipefail

workdir="${0:A:h}"
cd "$workdir"

label="com.kobe.vn11-bridge"
domain="gui/$(/usr/bin/id -u)"
source_plist="$workdir/$label.plist"
target_dir="$HOME/Library/LaunchAgents"
target_plist="$target_dir/$label.plist"

/bin/mkdir -p "$target_dir"
/bin/cp "$source_plist" "$target_plist"

# A stray login item pointing at the runtime binary launches an unmanaged
# duplicate at every login that races the LaunchAgent for the HID seize.
# The LaunchAgent is the only supported way to start the runtime.
for stray_item in VN11BridgeRuntime vn11_bridge; do
  if /usr/bin/osascript -e "tell application \"System Events\" to delete login item \"$stray_item\"" 2>/dev/null; then
    echo "Removed stray login item: $stray_item"
  fi
done

/bin/launchctl bootout "$domain/$label" 2>/dev/null || true
"$workdir/stop_vn11_bridge.sh" --manual-only
/bin/launchctl bootstrap "$domain" "$target_plist"
/bin/launchctl enable "$domain/$label" 2>/dev/null || true
/bin/launchctl kickstart -k "$domain/$label"

echo "Installed and started $label"
