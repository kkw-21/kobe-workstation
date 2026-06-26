#!/bin/zsh
set -u

script_dir="${0:A:h}"
cd "$script_dir" || exit 1

if /usr/bin/pgrep -x vn11_bridge >/dev/null; then
    echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) vn11_bridge already running"
    exit 0
fi

/usr/bin/pkill -f "$script_dir/run_vn11_bridge_forever.sh" 2>/dev/null || true
/usr/bin/pkill -x vn11_bridge 2>/dev/null || true
/bin/rm -f /tmp/vn11_bridge_forever.lock/pid 2>/dev/null || true
/bin/rmdir /tmp/vn11_bridge_forever.lock 2>/dev/null || true

/usr/bin/nohup "$script_dir/run_vn11_bridge_forever.sh" >/dev/null 2>&1 &
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) started vn11_bridge supervisor"
