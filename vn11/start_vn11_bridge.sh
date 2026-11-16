#!/bin/zsh
set -u

script_dir="${0:A:h}"
cd "$script_dir" || exit 1

label="com.kobe.vn11-bridge"
domain="gui/$(/usr/bin/id -u)"
launch_agent_plist="$HOME/Library/LaunchAgents/$label.plist"
status_file="$script_dir/vn11_bridge.status"
start_lock_dir="/tmp/vn11_bridge_start.lock"

lock_acquired=false
for _ in {1..25}; do
    if /bin/mkdir "$start_lock_dir" 2>/dev/null; then
        lock_acquired=true
        break
    fi
    sleep 0.2
done

if [[ "$lock_acquired" != true ]]; then
    echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) vn11_bridge start lock busy"
    exit 1
fi

trap '/bin/rm -rf "$start_lock_dir" 2>/dev/null || true' EXIT INT TERM

bridge_seized() {
    local pid
    pid="$(/usr/bin/awk -F= '/^pid=/ { print $2; exit }' "$status_file" 2>/dev/null || true)"
    [[ -r "$status_file" ]] &&
        /usr/bin/grep -q '^mode=seize$' "$status_file" &&
        /usr/bin/grep -q '^device=connected$' "$status_file" &&
        [[ -n "$pid" ]] &&
        /bin/kill -0 "$pid" 2>/dev/null
}

runtime_running() {
    /usr/bin/pgrep -x VN11BridgeRuntime >/dev/null || /usr/bin/pgrep -x vn11_bridge >/dev/null
}

runtime_count() {
    { /usr/bin/pgrep -x VN11BridgeRuntime; /usr/bin/pgrep -x vn11_bridge; } 2>/dev/null | /usr/bin/grep -c .
}

# A healthy system has exactly one runtime. More than one means a stray copy
# (e.g. from a login item) is racing the managed one for the HID seize —
# fall through to a clean restart instead of reporting "already running".
if runtime_running && bridge_seized && [[ "$(runtime_count)" -eq 1 ]]; then
    echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) vn11_bridge already running and seized"
    exit 0
fi

if [[ "$(runtime_count)" -gt 1 ]]; then
    echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) duplicate vn11_bridge runtimes detected; restarting cleanly"
elif runtime_running; then
    echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) vn11_bridge running but not seized; restarting"
fi

if [[ -r "$launch_agent_plist" ]]; then
    "$script_dir/stop_vn11_bridge.sh" --manual-only
    /bin/launchctl bootout "$domain/$label" 2>/dev/null || true
    /bin/launchctl bootstrap "$domain" "$launch_agent_plist" 2>/dev/null || true
    /bin/launchctl enable "$domain/$label" 2>/dev/null || true
    /bin/launchctl kickstart -k "$domain/$label"
    echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) started vn11_bridge through launchd"
    exit 0
fi

"$script_dir/stop_vn11_bridge.sh" --manual-only

/usr/bin/nohup "$script_dir/run_vn11_bridge_forever.sh" >/dev/null 2>&1 &!
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) started vn11_bridge supervisor"
