#!/bin/zsh
# Open a normal macOS SSH login so the local dashboard can reuse that session.
set -eu
case "${1:-}" in
  "") printf '1  Starbase (development)\n2  Marina (storage)\nChoose a machine [1]: '; read choice; choice=${choice:-1} ;;
  *) choice=$1 ;;
esac
case "$choice" in
  1|Starbase) host=Starbase.local; account=dev-m5; machine=starbase ;;
  2|Marina) host=Marina.local; account=save-m5; machine=marina ;;
  *) echo 'Unknown machine'; exit 1 ;;
esac
socket_dir="$HOME/.ssh/workstation-sessions"
mkdir -p -m 700 "$socket_dir"
echo "Connect to $account@$host. Verify the host fingerprint on first connection."
echo "After login, Dashboard will run one device check on the selected Mac using the signed Workstation runner."
/usr/bin/ssh -o ControlMaster=auto -o ControlPersist=30m -o ForwardAgent=no -o ClearAllForwardings=yes -o ConnectTimeout=5 -S "$socket_dir/$machine" "$account@$host" '/usr/sbin/scutil --get ComputerName'
echo 'Authenticated. The dashboard can reuse the connection for 30 minutes after its last use.'

board=http://127.0.0.1:4317
target=${host%.local}
run_id=$(/usr/bin/uuidgen | /usr/bin/tr '[:upper:]' '[:lower:]')
payload=$(/usr/bin/printf '{"id":"%s","target":"%s","action":"machine"}' "$run_id" "$target")
/usr/bin/curl --silent --show-error --fail --max-time 45 "$board/api/workstation/start" -H "Origin: $board" -H 'Content-Type: application/json' --data-binary "$payload"
echo
/usr/bin/open "$board/#remote-tasks"
