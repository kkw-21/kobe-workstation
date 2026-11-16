#!/bin/zsh
set -eu

script_dir="${0:A:h}"

# Preserve the installed runtime's Zoom In entry point.
# Send Command+period directly, without activating another app.
{
    echo "$(/bin/date -u +%Y-%m-%dT%H:%M:%SZ) Zoom In -> command+period"
    /usr/bin/osascript <<'APPLESCRIPT'
tell application "System Events"
    key code 47 using {command down}
end tell
APPLESCRIPT
} >> "$script_dir/zoom_in_shortcut.log" 2>&1
