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

while true; do
    "$bridge_binary" >> vn11_bridge.log 2>&1
    exit_status=$?
    restart_delay=2
    if [[ "$exit_status" -eq 2 ]]; then
        restart_delay=15
    elif [[ "$exit_status" -eq 3 ]]; then
        restart_delay=60
    fi
    echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) vn11_bridge exited status=$exit_status; restarting in ${restart_delay}s" >> vn11_bridge.log
    sleep "$restart_delay"
done
