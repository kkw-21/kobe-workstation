#!/bin/zsh
# Run after `git pull` on either Mac: rebuilds and restarts everything this Mac
# runs, then says whether a privacy grant has to be given again.
#
#   cd ~/kobe-workstation && git pull --ff-only && ./update.sh
#
# After the first run this happens by itself: see autoupdate.sh, which calls
# this script, with --menu-only when only the menu app changed.
set -euo pipefail

repo_dir="${0:A:h}"
cd "$repo_dir"

install_dir="$HOME/Library/Application Support/KobeWorkstation"
peer_conf="$HOME/.config/kobe-workstation/peer.conf"

if [[ ! -f "$peer_conf" ]]; then
  echo "error: $peer_conf not found. Run ./setup_receiver.sh or ./setup_sender.sh first."
  exit 1
fi
role="$(/usr/bin/awk -F= '/^role[ =]/ { gsub(/[ \t]/, "", $2); print $2; exit }' "$peer_conf")"

# What macOS ties a grant to: the signing team, or for an unsigned (ad-hoc)
# build the hash of that one build.
grant_key() {
  [[ -e "$1" ]] || { echo "missing"; return }
  local info team
  info="$(/usr/bin/codesign -dvvv "$1" 2>&1 || true)"
  team="$(echo "$info" | /usr/bin/awk -F= '/^TeamIdentifier=/ { print $2 }')"
  if [[ -n "$team" && "$team" != "not set" ]]; then
    echo "team $team"
  else
    echo "adhoc $(echo "$info" | /usr/bin/awk -F= '/^CDHash=/ { print $2 }')"
  fi
}

# Binaries that need Accessibility on this Mac.
watched=("$install_dir/MouseBridge")
[[ "$role" == "receiver" ]] && watched+=("$install_dir/LovelyRemoteReceiver")
typeset -A before
for binary in $watched; do before[$binary]="$(grant_key "$binary")"; done

# The commit being installed. The menu reports it to the other Mac and to the
# board; autoupdate.sh compares it with the checkout. Local edits are marked,
# so that committing them counts as a new version.
version="$(/usr/bin/git rev-parse HEAD 2>/dev/null || echo unknown)"
[[ -z "$(/usr/bin/git status --porcelain --untracked-files=no 2>/dev/null)" ]] || version="$version+edits"

if [[ "${1:-}" == "--menu-only" ]]; then
  echo "$version" > "$install_dir/version"
  ./setup_menu.sh
  ./setup_update.sh
  echo "================ Menu updated ($role, ${version:0:7}) ================"
  exit 0
fi

case "$role" in
  receiver) ./setup_receiver.sh ;;
  sender)   ./vn11/build_and_install.sh ;;
  *) echo "error: role in $peer_conf is '$role', expected sender or receiver"; exit 1 ;;
esac
./setup_mouse.sh
echo "$version" > "$install_dir/version"
./setup_menu.sh
./setup_update.sh

echo
echo "================ Update finished ($role, ${version:0:7}) ================"
regrant=()
adhoc=0
for binary in $watched; do
  after="$(grant_key "$binary")"
  if [[ "$after" == adhoc* ]]; then
    adhoc=1
    echo "  ${binary:t}: ad-hoc signature"
  else
    echo "  ${binary:t}: signed by $after"
  fi
  # An ad-hoc build is listed every time: an earlier rebuild may already have
  # cost it the grant, and there is no way to ask macOS from here.
  if [[ "$after" != "${before[$binary]}" || "$after" == adhoc* ]]; then regrant+=("$binary"); fi
done

if (( adhoc )); then
  echo
  echo "No signing certificate was found in this Mac's keychain, so the builds are"
  echo "ad-hoc signed and lose their Accessibility grant on every rebuild. To stop"
  echo "that, install the same Developer ID certificate the other Mac uses, then"
  echo "run ./update.sh again."
fi

if (( ${#regrant} )); then
  echo
  echo "Accessibility has to be checked, and granted again if it is off, for:"
  for binary in $regrant; do echo "    $binary"; done
  echo "System Settings and Finder are opening. In the Accessibility list, remove"
  echo "the old entry of each one (select it, click -), then drag the file in from"
  echo "Finder and switch it on. Nothing needs restarting afterwards."
  /usr/bin/open "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
  /usr/bin/open -R $regrant
else
  echo
  echo "Signatures are unchanged: the existing Accessibility grants still apply."
fi
