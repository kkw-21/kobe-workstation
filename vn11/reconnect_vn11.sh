#!/bin/zsh
set -u

workdir="${0:A:h}"
cd "$workdir" || exit 1
status_file="$workdir/vn11_bridge.status"

log() {
    echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) reconnect: $*" >> vn11_bridge.log
}

vn11_hid_connected() {
    ioreg -r -c IOHIDDevice -l 2>/dev/null | /usr/bin/awk '
      /"Product" = "VN11"/ { found = 1 }
      END { exit(found ? 0 : 1) }
    '
}

bridge_seized() {
    local pid
    pid="$(/usr/bin/awk -F= '/^pid=/ { print $2; exit }' "$status_file" 2>/dev/null || true)"
    [[ -r "$status_file" ]] &&
        /usr/bin/grep -q '^mode=seize$' "$status_file" &&
        /usr/bin/grep -q '^device=connected$' "$status_file" &&
        [[ -n "$pid" ]] &&
        /bin/kill -0 "$pid" 2>/dev/null
}

wait_for_bridge_seize() {
    for _ in {1..12}; do
        if bridge_seized; then
            return 0
        fi
        sleep 0.5
    done
    return 1
}

status_snapshot() {
    if [[ -r "$status_file" ]]; then
        /usr/bin/tr '\n' ' ' < "$status_file"
    else
        echo "no status file"
    fi
}

wake_vn11_bluetooth() {
    if [[ -x "$workdir/VN11Connect" ]]; then
        "$workdir/VN11Connect" >> vn11_bridge.log 2>&1 || true
    elif [[ -x "/Users/kobe/Documents/Kobe Life/vn11_connect" ]]; then
        "/Users/kobe/Documents/Kobe Life/vn11_connect" >> vn11_bridge.log 2>&1 || true
    fi
}

log "requested"
wake_vn11_bluetooth

"$workdir/stop_vn11_bridge.sh"

sleep 1
wake_vn11_bluetooth
./start_vn11_bridge.sh >> vn11_bridge.log 2>&1 || true

if wait_for_bridge_seize; then
    log "bridge seized VN11 after restart"
    exit 0
fi

for _ in {1..2}; do
    if bridge_seized; then
        log "bridge seized VN11 while waiting"
        exit 0
    fi
    sleep 1
done

if vn11_hid_connected; then
    log "VN11 is in Bluetooth/HID, but bridge did not seize it: $(status_snapshot)"
    osascript -e 'display notification "VN11 is paired, but the bridge could not capture its HID stream. Toggle Input Monitoring for VN11BridgeRuntime once, then click Lovely Remote Off again." with title "Lovely Remote not captured"' 2>/dev/null || true
    exit 2
fi

log "VN11 still missing from HID; opening Bluetooth Settings"
open "x-apple.systempreferences:com.apple.BluetoothSettings" 2>/dev/null || open "/System/Library/PreferencePanes/Bluetooth.prefPane" 2>/dev/null || true
osascript -e 'display notification "VN11 is not broadcasting to macOS. Power-cycle VN11 or press a button, then click it in Bluetooth Settings." with title "Lovely Remote offline"' 2>/dev/null || true
exit 1
