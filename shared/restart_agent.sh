#!/bin/zsh
# Reloads and starts one LaunchAgent:
#   shared/restart_agent.sh <label> <plist> [process name]
#
# With a process name, every copy of that program is stopped first, including
# a leftover one launchd no longer knows about.
#
# `launchctl bootout` returns before the old process has gone, and `bootstrap`
# fails with "5: Input/output error" until it has, so bootstrap is retried.
set -euo pipefail

label="$1"
plist="$2"
process="${3:-}"
domain="gui/$(/usr/bin/id -u)"

/bin/launchctl bootout "$domain/$label" 2>/dev/null || true
if [[ -n "$process" ]]; then
  /usr/bin/pkill -x "$process" 2>/dev/null || true
  for attempt in {1..20}; do
    /usr/bin/pgrep -x "$process" >/dev/null 2>&1 || break
    /bin/sleep 0.25
  done
fi
for attempt in {1..20}; do
  /bin/launchctl bootstrap "$domain" "$plist" 2>/dev/null && break
  /bin/sleep 0.5
done
if ! /bin/launchctl print "$domain/$label" >/dev/null 2>&1; then
  echo "error: could not load $label. Try again:  launchctl bootstrap $domain \"$plist\""
  exit 1
fi
/bin/launchctl kickstart -k "$domain/$label"
