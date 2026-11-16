#!/bin/zsh
set -u

script_dir="${0:A:h}"
LOG="$script_dir/open_slack_channel.log"
TEAM_ID="T0AJH93LW4T"
CHANNEL_ID="C0AK5UE4YCD"
SLACK_URL="slack://channel?team=${TEAM_ID}&id=${CHANNEL_ID}"

{
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) opening Slack team=${TEAM_ID} channel=${CHANNEL_ID}"

  /usr/bin/osascript <<'OSA'
tell application "Slack" to activate
delay 0.2
tell application "System Events"
  keystroke "2" using command down
end tell
delay 0.15
OSA

  /usr/bin/open "${SLACK_URL}"
  sleep 0.3
  /usr/bin/osascript -e 'tell application "Slack" to activate'
} >>"${LOG}" 2>&1
