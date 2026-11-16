#!/bin/zsh
set -u

workdir="${0:A:h}"
cd "$workdir" || exit 1

label="com.kobe.vn11-bridge"
domain="gui/$(/usr/bin/id -u)"
supervisor_script="$workdir/run_vn11_bridge_forever.sh"
status_file="$workdir/vn11_bridge.status"
lock_dir="/tmp/vn11_bridge_forever.lock"
manual_only=false

if [[ "${1:-}" == "--manual-only" ]]; then
    manual_only=true
fi

supervisor_pids() {
    /bin/ps -axo pid=,command= | /usr/bin/awk -v script="$supervisor_script" '
      index($0, script) > 0 { print $1 }
    '
}

kill_supervisors() {
    local pid
    supervisor_pids | while read -r pid; do
        [[ -n "$pid" ]] && /bin/kill "$pid" 2>/dev/null || true
    done

    sleep 0.3

    supervisor_pids | while read -r pid; do
        [[ -n "$pid" ]] && /bin/kill -9 "$pid" 2>/dev/null || true
    done
}

if [[ "$manual_only" != true ]]; then
    /bin/launchctl bootout "$domain/$label" 2>/dev/null || true
fi

kill_supervisors
/usr/bin/pkill -x VN11BridgeRuntime 2>/dev/null || true
/usr/bin/pkill -x vn11_bridge 2>/dev/null || true
/bin/rm -rf "$lock_dir" 2>/dev/null || true
/bin/rm -f "$status_file" 2>/dev/null || true
