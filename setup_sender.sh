#!/bin/zsh
# Run on the Mac the Bluetooth remote is paired with.
#
#   ./setup_sender.sh <receiver-host.local>
#
# Writes the peer config, then rebuilds and restarts the VN11 bridge so every
# press is first offered to the Mac the mouse is on.
set -euo pipefail

repo_dir="${0:A:h}"
cd "$repo_dir"

install_dir="$HOME/Library/Application Support/KobeWorkstation"
config_dir="$HOME/.config/kobe-workstation"
peer_conf="$config_dir/peer.conf"
peer_host="${1:-}"

if [[ -z "$peer_host" ]]; then
  echo "usage: ./setup_sender.sh <receiver-host.local>"
  exit 64
fi

echo -n "Paste the secret from the receiver's peer.conf (input hidden): "
read -rs secret
echo
if [[ -z "$secret" ]]; then
  echo "error: empty secret"
  exit 1
fi

/bin/mkdir -p "$config_dir" "$install_dir"
umask 077
{
  echo "role = sender"
  echo "peer_host = $peer_host"
  echo "port = 47811"
  echo "secret = $secret"
  echo "# How long a press waits for the other Mac before running locally."
  echo "timeout_ms = 120"
  echo "# cursor | session | hid - how this Mac decides it has the mouse"
  echo "activity = cursor"
} > "$peer_conf"
/bin/chmod 600 "$peer_conf"
umask 022
echo "==> Wrote $peer_conf"

echo "==> Building the link checker"
/bin/mkdir -p .build/tool
/bin/cp shared/peer_tool.swift .build/tool/main.swift
/usr/bin/swiftc .build/tool/main.swift shared/peer_link.swift -o "$install_dir/WorkstationPeer"

echo "==> Rebuilding and restarting the VN11 bridge"
./vn11/build_and_install.sh

echo
echo "Sender ready. If the remote stops responding after this rebuild, re-enable"
echo "VN11BridgeRuntime under Privacy & Security > Input Monitoring, then click"
echo "the Lovely Remote menu item once to reconnect."
echo
echo "Check who has the mouse (move the pointer between the Macs while it runs):"
echo "  \"$install_dir/WorkstationPeer\" probe"
