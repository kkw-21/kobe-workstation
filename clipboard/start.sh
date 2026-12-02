#!/bin/bash
set -o pipefail
cd "$HOME/Library/Application Support/KobeWorkstation" || exit 1
# Use Workstation's Starbase SSH master when it is available.
socket="$HOME/.ssh/workstation-sessions/starbase-27aab0c7f2af38"
/usr/bin/ssh -T -S "$socket" -o BatchMode=yes -o ConnectTimeout=4 -o ServerAliveInterval=10 -o ServerAliveCountMax=2 starbase \
  'set -o pipefail; /usr/bin/log stream --style ndjson --predicate '\''process == "useractivityd" AND category == "pasteboard-server" AND eventMessage CONTAINS "Got type update from client, gen:"'\'' | "$HOME/Library/Application Support/KobeWorkstation/StarbaseClipboard" send' \
  | ./StarbaseClipboard receive
