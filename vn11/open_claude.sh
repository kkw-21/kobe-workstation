#!/bin/zsh
set -u

script_dir="${0:A:h}"
log_file="$script_dir/open_claude.log"

timestamp() {
    /bin/date -u +%Y-%m-%dT%H:%M:%SZ
}

log() {
    echo "$(timestamp) $*" >> "$log_file"
}

log "open_claude invoked"
log "single click -> Claude Desktop"
"$script_dir/focus_claude_desktop.sh"
