#!/bin/zsh
set -u

script_dir="${0:A:h}"
log_file="$script_dir/focus_claude_desktop.log"
helper="$script_dir/focus_claude_prompt.swift"

{
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) focus_claude_desktop invoked"

/usr/bin/open -b com.anthropic.claudefordesktop

/usr/bin/osascript <<'APPLESCRIPT'
tell application id "com.anthropic.claudefordesktop"
    reopen
    activate
end tell
delay 0.35

tell application "System Events"
    if exists process "Claude" then
        tell process "Claude"
            set frontmost to true
            repeat 12 times
                delay 0.1
                if (count of windows) > 0 then
                    exit repeat
                end if
            end repeat

            if (count of windows) > 0 then
                try
                    perform action "AXRaise" of window 1
                end try
            else
                error "Claude process exists but has no windows"
            end if
        end tell
    else
        error "Claude process not found"
    end if
end tell
return "Claude Desktop surfaced"
APPLESCRIPT

if [[ ! -f "$helper" ]]; then
    echo "missing helper: $helper"
    exit 1
fi

/usr/bin/swift "$helper"
} >> "$log_file" 2>&1
