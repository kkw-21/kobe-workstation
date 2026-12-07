#!/bin/zsh
# Run on BOTH Macs, after setup_receiver.sh / setup_sender.sh.
#
# Installs the Kobe Workstation menu-bar app: status of the remote link and
# the mouse bridge, restart/start/stop, button table, logs and settings. The
# same app adapts to this Mac's role in peer.conf. It starts at login.
set -euo pipefail

repo_dir="${0:A:h}"
cd "$repo_dir"

app_dir="$HOME/Applications/Kobe Workstation.app"
binary="KobeWorkstationMenu"
label="com.kobe.workstation.menu"

echo "==> Building"
/bin/mkdir -p .build/menu
/bin/cp menu/workstation_menu.swift .build/menu/main.swift
/usr/bin/clang -fobjc-arc -c menu/claude_draft.m -o .build/menu/claude_draft.o
/usr/bin/clang -fobjc-arc -c menu/move_window.m -o .build/menu/move_window.o
/usr/bin/swiftc .build/menu/move_window.o .build/menu/claude_draft.o .build/menu/main.swift menu/desk.swift menu/usage.swift menu/space_control.swift menu/live_desktop.swift shared/live_viewer_policy.swift shared/peer_link.swift -o ".build/$binary"

echo "==> Installing $app_dir"
/bin/mkdir -p "$app_dir/Contents/MacOS"
/bin/cp ".build/$binary" "$app_dir/Contents/MacOS/$binary"
/bin/cat > "$app_dir/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>$binary</string>
  <key>CFBundleIdentifier</key><string>$label</string>
  <key>CFBundleName</key><string>Kobe Workstation</string>
  <key>CFBundleDisplayName</key><string>Kobe Workstation</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSUIElement</key><true/>
  <key>NSAppTransportSecurity</key><dict><key>NSAllowsLocalNetworking</key><true/></dict>
</dict>
</plist>
PLIST
./shared/sign.sh "$label" "$app_dir"

echo "==> Installing LaunchAgent $label (starts the menu at login)"
plist="$HOME/Library/LaunchAgents/$label.plist"
/bin/mkdir -p "$HOME/Library/LaunchAgents"
# No KeepAlive: Quit in the menu really quits until the next login.
/bin/cat > "$plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$label</string>
  <key>ProgramArguments</key><array><string>$app_dir/Contents/MacOS/$binary</string></array>
  <key>RunAtLoad</key><true/>
</dict>
</plist>
PLIST
domain="gui/$(/usr/bin/id -u)"
/bin/launchctl bootout "$domain/$label" 2>/dev/null || true
# A copy opened from Finder or the privacy pane can outlive the LaunchAgent.
# Stop only this user's menu process with this exact executable and no CLI args.
# Otherwise the old listener may keep the peer port and answer snapshot requests.
menu_path="$app_dir/Contents/MacOS/$binary"
for pid in $(/bin/ps -U "$(/usr/bin/id -un)" -o pid=,command= | /usr/bin/awk -v target="$menu_path" '{pid=$1; sub(/^[[:space:]]*[0-9]+[[:space:]]+/, ""); if ($0 == target) print pid}'); do
  /bin/kill -TERM "$pid" 2>/dev/null || true
done
# bootout returns before the old menu has gone; bootstrap fails until it has.
for attempt in 1 2 3 4 5 6 7 8 9 10; do
  /bin/launchctl bootstrap "$domain" "$plist" 2>/dev/null && break
  /bin/sleep 0.5
done
/bin/launchctl print "$domain/$label" >/dev/null

echo
echo "Menu installed: look for the display-and-laptop icon in the menu bar."
echo "A dot on its corner means a bridge is stopped (red) or needs a permission (orange)."
