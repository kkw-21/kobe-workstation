#!/bin/zsh
set -eu

script_dir="${0:A:h}"
log_file="$script_dir/toggle_claude_dictation.log"

{
echo "$(/bin/date -u +%Y-%m-%dT%H:%M:%SZ) Zoom In -> Claude dictation toggle"

# Surface Claude and focus the current chat before toggling its dictation.
"$script_dir/focus_claude_desktop.sh"

/usr/bin/osascript <<'APPLESCRIPT'
tell application "System Events"
    set claudeProcesses to application processes whose bundle identifier is "com.anthropic.claudefordesktop"
    if (count of claudeProcesses) is 0 then error "Claude process not found"
    set claudeProcess to item 1 of claudeProcesses
    if not (frontmost of claudeProcess) then error "Claude lost focus; dictation shortcut cancelled"
    tell claudeProcess
        keystroke "d" using {command down}
    end tell
end tell
return "Sent Command+D to Claude"
APPLESCRIPT
} >> "$log_file" 2>&1
