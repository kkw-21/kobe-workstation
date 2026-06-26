#!/bin/zsh
set -u

script_dir="${0:A:h}"
log_file="$script_dir/focus_codex.log"

{
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) focus_codex invoked"

/usr/bin/open -b com.openai.codex

/usr/bin/osascript <<'APPLESCRIPT'
tell application id "com.openai.codex"
    reopen
    activate
end tell
delay 0.25

tell application "System Events"
    if exists process "Codex" then
        tell process "Codex"
            set frontmost to true
            delay 0.1
            if (count of windows) > 0 then
                try
                    perform action "AXRaise" of window 1
                end try
                delay 0.1
                set {x, y} to position of window 1
                set {w, h} to size of window 1
                set targetX to (x + (w / 2)) as integer
                set targetY to (y + h - 72) as integer
                click at {targetX, targetY}
            else
                error "Codex process exists but has no windows"
            end if
        end tell
    else
        error "Codex process not found"
    end if
end tell
APPLESCRIPT
} >> "$log_file" 2>&1
