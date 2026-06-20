#!/bin/zsh
set -u

workdir="${0:A:h}"
cd "$workdir" || exit 1

log() {
    echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) reconnect: $*" >> vn11_bridge.log
}

vn11_hid_connected() {
    ioreg -r -c IOHIDDevice -l 2>/dev/null | /usr/bin/awk '
      /"Product" = "VN11"/ { found = 1 }
      END { exit(found ? 0 : 1) }
    '
}

log "requested"

screen -S vn11_bridge -X quit 2>/dev/null || true
pkill -x vn11_bridge 2>/dev/null || true
pkill -f "$workdir/run_vn11_bridge_forever.sh" 2>/dev/null || true
rm -f /tmp/vn11_bridge_forever.lock/pid 2>/dev/null || true
rmdir /tmp/vn11_bridge_forever.lock 2>/dev/null || true

sleep 1
./start_vn11_bridge.sh >> vn11_bridge.log 2>&1 || true

if vn11_hid_connected; then
    log "VN11 already present in HID after bridge restart"
    exit 0
fi

for _ in {1..2}; do
    if vn11_hid_connected; then
        log "VN11 appeared in HID while waiting"
        exit 0
    fi
    sleep 1
done

log "VN11 still missing from HID; opening Bluetooth Settings"
open "x-apple.systempreferences:com.apple.BluetoothSettings" 2>/dev/null || open "/System/Library/PreferencePanes/Bluetooth.prefPane" 2>/dev/null || true
osascript -e 'display notification "VN11 is not broadcasting to macOS. Power-cycle VN11 or press a button, then click it in Bluetooth Settings." with title "VN11 still offline"' 2>/dev/null || true
exit 1
