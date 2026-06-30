#!/bin/zsh
set -u

script_dir="${0:A:h}"
log_file="$script_dir/open_claude.log"
state_file="$script_dir/open_claude.state"
lock_dir="/tmp/vn11_open_claude.lock"
double_click_seconds="0.70"
single_click_delay="0.72"
claude_url="https://claude.ai/new"

timestamp() {
    /bin/date -u +%Y-%m-%dT%H:%M:%SZ
}

now_seconds() {
    /usr/bin/perl -MTime::HiRes=time -e 'printf "%.6f\n", time'
}

log() {
    echo "$(timestamp) $*" >> "$log_file"
}

with_lock() {
    local waited=0
    while ! /bin/mkdir "$lock_dir" 2>/dev/null; do
        sleep 0.02
        waited=$((waited + 1))
        if [[ "$waited" -gt 50 ]]; then
            log "lock timeout"
            return 1
        fi
    done
    return 0
}

unlock() {
    /bin/rmdir "$lock_dir" 2>/dev/null || true
}

schedule_single_click() {
    local token="$1"
    (
        sleep "$single_click_delay"
        if with_lock; then
            local current_token=""
            local current_time=""
            if [[ -r "$state_file" ]]; then
                read -r current_token current_time < "$state_file"
            fi

            if [[ "$current_token" == "$token" ]]; then
                echo "idle $(now_seconds)" > "$state_file"
                unlock
                log "single click -> Chrome Claude"
                /usr/bin/open -a "Google Chrome" "$claude_url"
            else
                unlock
                log "single click canceled by double click"
            fi
        fi
    ) >/dev/null 2>&1 &
}

log "open_claude invoked"

if ! with_lock; then
    /usr/bin/open -a "Google Chrome" "$claude_url"
    exit 0
fi

now="$(now_seconds)"
last_token=""
last_time="0"
if [[ -r "$state_file" ]]; then
    read -r last_token last_time < "$state_file"
fi

delta="$(/usr/bin/awk -v now="$now" -v last="$last_time" 'BEGIN { printf "%.6f", now - last }')"
is_double="$(/usr/bin/awk -v delta="$delta" -v window="$double_click_seconds" 'BEGIN { print (delta >= 0 && delta <= window) ? "yes" : "no" }')"

if [[ "$last_token" != "" && "$last_token" != "idle" && "$is_double" == "yes" ]]; then
    echo "idle $now" > "$state_file"
    unlock
    log "double click -> Claude Desktop"
    "$script_dir/focus_claude_desktop.sh"
    exit 0
fi

token="pending-$now-$$-$RANDOM"
echo "$token $now" > "$state_file"
unlock
log "single click pending token=$token"
schedule_single_click "$token"
