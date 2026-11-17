#!/bin/zsh
# Run on BOTH Macs (update.sh does it). Installs the LaunchAgent that runs
# autoupdate.sh at login and every five minutes.
set -euo pipefail

repo_dir="${0:A:h}"
label="com.kobe.workstation.update"
plist="$HOME/Library/LaunchAgents/$label.plist"
install_dir="$HOME/Library/Application Support/KobeWorkstation"
/bin/mkdir -p "$HOME/Library/LaunchAgents" "$install_dir"

new_plist="$(/bin/cat <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$label</string>
  <key>ProgramArguments</key><array><string>/bin/zsh</string><string>$repo_dir/autoupdate.sh</string></array>
  <key>RunAtLoad</key><true/>
  <key>StartInterval</key><integer>300</integer>
  <key>ProcessType</key><string>Background</string>
  <key>EnvironmentVariables</key><dict>
    <key>PATH</key><string>/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
  </dict>
</dict>
</plist>
PLIST
)"

domain="gui/$(/usr/bin/id -u)"
loaded=0
/bin/launchctl print "$domain/$label" >/dev/null 2>&1 && loaded=1
if (( loaded )) && [[ -f "$plist" && "$(/bin/cat "$plist")" == "$new_plist" ]]; then
  echo "==> Automatic updates already installed"
  exit 0
fi
echo "$new_plist" > "$plist"
if [[ -n "${KOBE_WORKSTATION_AUTOUPDATE:-}" ]]; then
  # Reloading the agent from inside its own run would kill this update.
  echo "==> Automatic update settings changed; they apply from the next login"
  exit 0
fi
echo "==> Installing LaunchAgent $label (checks for updates every 5 minutes)"
/bin/launchctl bootout "$domain/$label" 2>/dev/null || true
for attempt in {1..20}; do
  /bin/launchctl bootstrap "$domain" "$plist" 2>/dev/null && break
  /bin/sleep 0.5
done
/bin/launchctl print "$domain/$label" >/dev/null
