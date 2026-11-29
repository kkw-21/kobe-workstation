#!/bin/bash
# Run from the signed app, in the login session which owns the devices.
set -euo pipefail
umask 077
resources="$(cd "$(dirname "$0")" && pwd)"
helpers="$(cd "$resources/../../Helpers" && pwd)"
domain="gui/$(id -u)"
base="$HOME/Library/Application Support"
mouse_dir="$base/KobeWorkstation"
remote_dir="$base/VN11Bridge"
cfg="$HOME/.config/kobe-workstation"
vn_cfg="$HOME/.config/vn11-bridge"
agents="$HOME/Library/LaunchAgents"
mkdir -p "$mouse_dir" "$remote_dir" "$cfg" "$vn_cfg" "$agents"
for binary in MouseBridge VN11BridgeRuntime; do /usr/bin/codesign --verify --strict "$helpers/$binary"; done
# Each destination is a private file on the same volume; running binaries are replaced by rename.
put() {
  local from="$1" to="$2" tmp
  if [[ -f "$to" ]] && cmp -s "$from" "$to"; then return; fi
  tmp="$(mktemp "${to}.install.XXXXXX")"
  if ! cp -p "$from" "$tmp" || ! mv -f "$tmp" "$to"; then rm -f "$tmp"; return 1; fi
}
[[ -e "$cfg/mouse.conf" ]] || put "$resources/mouse.default.conf" "$cfg/mouse.conf"
[[ -e "$vn_cfg/ok_mode" ]] || printf '%s\n' typeless > "$vn_cfg/ok_mode"
put "$helpers/MouseBridge" "$mouse_dir/MouseBridge"
put "$helpers/VN11BridgeRuntime" "$remote_dir/VN11BridgeRuntime"
for helper in "$resources"/vn11/*; do put "$helper" "$remote_dir/${helper##*/}"; done
install_agent() {
 local label="$1" dir="$2" program="$3" plist="$agents/$1.plist" tmp
 if [[ ! -e "$plist" ]]; then
   tmp="$(mktemp "$agents/.accessory.XXXXXX")"
   /usr/bin/plutil -create xml1 "$tmp"
   /usr/bin/plutil -insert Label -string "$label" "$tmp"
   /usr/bin/plutil -insert ProgramArguments -xml '<array/>' "$tmp"
   /usr/bin/plutil -insert ProgramArguments.0 -string "$program" "$tmp"
   /usr/bin/plutil -insert WorkingDirectory -string "$dir" "$tmp"
   /usr/bin/plutil -insert RunAtLoad -bool YES "$tmp"
   /usr/bin/plutil -insert KeepAlive -bool YES "$tmp"
   /usr/bin/plutil -insert ThrottleInterval -integer 15 "$tmp"
   /usr/bin/plutil -insert StandardErrorPath -string "$dir/${4}.log" "$tmp"
   /usr/bin/plutil -insert StandardOutPath -string "$dir/${4}.log" "$tmp"
   mv "$tmp" "$plist"
 fi
 if launchctl print "$domain/$label" >/dev/null 2>&1; then
   launchctl kickstart -k "$domain/$label"
 else
   launchctl bootstrap "$domain" "$plist"
 fi
 launchctl print "$domain/$label" >/dev/null
}
install_agent com.kobe.workstation.mouse "$mouse_dir" "$mouse_dir/MouseBridge" mouse
install_agent com.kobe.vn11-bridge "$remote_dir" "$remote_dir/VN11BridgeRuntime" vn11_bridge.launchd
echo '本机外设支持已安装。'
