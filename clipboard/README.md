# Starbase text clipboard fallback

On Max, the fallback supplements macOS Universal Clipboard when pasting plain text copied on Starbase. It uses the existing SSH connection, leaves matching native clipboard content intact, and keeps incoming writes local to Max. The helper skips images, files, marked protected items, and copies that were kept local on Starbase. It sends text through SSH and does not log the contents.

## Install

Run on Max from this directory. Both Macs must be Apple Silicon and the `starbase` SSH alias must already connect to the logged-in Starbase user without a prompt. Enable this only for a pair of Macs where the Starbase user has opted in to clipboard forwarding.

```bash
set -e
build_dir=$(mktemp -d)
trap 'rm -f "$build_dir/StarbaseClipboard"; rmdir "$build_dir"' EXIT
swiftc -O StarbaseClipboard.swift -o "$build_dir/StarbaseClipboard"
install_dir="$HOME/Library/Application Support/KobeWorkstation"
label="com.kobe.workstation.starbase-clipboard"
agent="$HOME/Library/LaunchAgents/$label.plist"

ssh -o BatchMode=yes starbase 'set -e
dir="$HOME/Library/Application Support/KobeWorkstation"
mkdir -p "$dir"
temp=$(mktemp "$dir/StarbaseClipboard.XXXXXX")
cat > "$temp"
chmod 700 "$temp"
mv -f "$temp" "$dir/StarbaseClipboard"' < "$build_dir/StarbaseClipboard"

mkdir -p "$install_dir" "$HOME/Library/LaunchAgents"
install -m 700 start.sh "$install_dir/starbase-clipboard.sh"
temp=$(mktemp "$install_dir/StarbaseClipboard.XXXXXX")
install -m 700 "$build_dir/StarbaseClipboard" "$temp"
mv -f "$temp" "$install_dir/StarbaseClipboard"
install -m 600 "$label.plist" "$agent"
plutil -replace ProgramArguments.1 -string "$install_dir/starbase-clipboard.sh" "$agent"

domain="gui/$(id -u)"
if launchctl print "$domain/$label" >/dev/null 2>&1; then
    launchctl kickstart -k "$domain/$label"
else
    launchctl bootstrap "$domain" "$agent"
fi
```

Use `launchctl list com.kobe.workstation.starbase-clipboard` to check the service. To disable it, run `launchctl disable "gui/$(id -u)/com.kobe.workstation.starbase-clipboard"` and then `launchctl bootout "gui/$(id -u)/com.kobe.workstation.starbase-clipboard"`.

The source-side filter relies on the clipboard generation reported by the macOS Continuity log. Check the event filter in `start.sh` if the fallback stops working after a macOS upgrade.
