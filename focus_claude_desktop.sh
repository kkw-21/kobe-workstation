#!/bin/zsh
set -u

script_dir="${0:A:h}"
log_file="$script_dir/focus_claude_desktop.log"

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
            set didClick to false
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
                repeat 10 times
                    try
                        set {x, y} to position of window 1
                        set {w, h} to size of window 1
                        set targetX to (x + (w / 2)) as integer
                        set targetY to (y + h - 175) as integer
                        click at {targetX, targetY}
                        set didClick to true
                        exit repeat
                    end try
                    delay 0.1
                end repeat
                if didClick is false then
                    error "Claude window exists but could not be clicked"
                end if
            else
                error "Claude process exists but has no windows"
            end if
        end tell
    else
        error "Claude process not found"
    end if
end tell
return "Claude Desktop focused"
APPLESCRIPT
} >> "$log_file" 2>&1
