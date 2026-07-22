#!/bin/zsh
set -u

script_dir="${0:A:h}"
cd "$script_dir" || exit 1

lock_dir="/tmp/vn11_bridge_forever.lock"
pid_file="$lock_dir/pid"
bridge_binary="./VN11BridgeRuntime"

if [[ ! -x "$bridge_binary" ]]; then
    bridge_binary="./vn11_bridge"
fi

if ! /bin/mkdir "$lock_dir" 2>/dev/null; then
    if [[ -r "$pid_file" ]]; then
        existing_pid="$(/bin/cat "$pid_file" 2>/dev/null || true)"
        if [[ -n "$existing_pid" ]] && /bin/kill -0 "$existing_pid" 2>/dev/null; then
            echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) vn11_bridge supervisor already running pid=$existing_pid" >> vn11_bridge.log
            exit 0
        fi
    fi

    /bin/rm -f "$pid_file" 2>/dev/null || true
    /bin/rmdir "$lock_dir" 2>/dev/null || true
    if ! /bin/mkdir "$lock_dir" 2>/dev/null; then
        echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) vn11_bridge supervisor lock is busy" >> vn11_bridge.log
        exit 0
    fi
fi

echo "$$" > "$pid_file"
trap '/bin/rm -f "$pid_file" 2>/dev/null || true; /bin/rmdir "$lock_dir" 2>/dev/null || true' EXIT INT TERM

kill_stray_runtimes() {
    # Any runtime alive at this point is not ours (our child has exited or not
    # started yet), e.g. a copy launched by a stray login item. Two runtimes
    # fight over the HID seize, so remove them before starting our own.
    local stray_pids
    stray_pids="$({ /usr/bin/pgrep -x VN11BridgeRuntime; /usr/bin/pgrep -x vn11_bridge; } 2>/dev/null)"
    [[ -z "$stray_pids" ]] && return 0
    echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) supervisor: killing stray runtime pid(s): ${stray_pids//$'\n'/ }" >> vn11_bridge.log
    echo "$stray_pids" | while read -r stray_pid; do
        [[ -n "$stray_pid" ]] && /bin/kill "$stray_pid" 2>/dev/null || true
    done
    sleep 1
}

while true; do
    kill_stray_runtimes
    "$bridge_binary" >> vn11_bridge.log 2>&1
    exit_status=$?
    restart_delay=2
    if [[ "$exit_status" -eq 2 ]]; then
        restart_delay=15
    fi
    echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) vn11_bridge exited status=$exit_status; restarting in ${restart_delay}s" >> vn11_bridge.log
    sleep "$restart_delay"
done
