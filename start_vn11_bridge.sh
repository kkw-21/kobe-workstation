#!/bin/zsh
set -u

script_dir="${0:A:h}"
quoted_script_dir="$(/usr/bin/printf '%q' "$script_dir")"
cd "$script_dir" || exit 1

for pid in $(/bin/ps -axo pid=,ppid=,args= | /usr/bin/awk -v script="$script_dir/run_vn11_bridge_forever.sh" '$2 == 1 && index($0, script) { print $1 }'); do
    /bin/kill "$pid" 2>/dev/null || true
done

if /usr/bin/screen -ls | /usr/bin/grep -q '[.]vn11_bridge'; then
    echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) vn11_bridge screen already running"
    exit 0
fi

/usr/bin/pkill -x vn11_bridge 2>/dev/null || true

/usr/bin/screen -dmS vn11_bridge /bin/zsh -lc "cd $quoted_script_dir && exec ./run_vn11_bridge_forever.sh"
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) started vn11_bridge screen"
