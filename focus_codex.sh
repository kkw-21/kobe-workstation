#!/bin/zsh
set -u

script_dir="${0:A:h}"
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) focus_codex invoked" >> "$script_dir/focus_codex.log"

/usr/bin/open -b com.openai.codex

/usr/bin/osascript <<'APPLESCRIPT' >/dev/null 2>&1
tell application id "com.openai.codex" to activate
delay 0.15

tell application "System Events"
    if exists process "Codex" then
        tell process "Codex"
            set frontmost to true
            delay 0.05
            try
                set {x, y} to position of window 1
                set {w, h} to size of window 1
                set targetX to (x + (w / 2)) as integer
                set targetY to (y + h - 72) as integer
                click at {targetX, targetY}
            end try
        end tell
    end if
end tell
APPLESCRIPT
