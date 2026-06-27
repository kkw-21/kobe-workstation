# VN11 Bridge

MacOS bridge and menu-bar controller for the VN11 Bluetooth camera remote.

This project is the recovery snapshot for Kobe's VN11 remote setup. The remote
appears as a Bluetooth Low Energy HID device and sends consumer/digitizer
reports that Karabiner does not handle reliably by itself, so the main mapping
lives in `vn11_bridge.swift`.

## Current Mapping

- OK: `Control + Q`
- Right: `Enter`
- Right double-click: open Slack workspace 2 and channel `C0AK5UE4YCD`
- Left: return to the previous focused window/context and restore mouse position
- Up: switch to the desktop on the right with `Control + Right`
- Up double-click: `Command + Space`
- Down: switch to the desktop on the left with `Control + Left`
- Down double-click: open Terminal
- Shutter: focus Codex and click its current input area
- Zoom In: open Gemini in Chrome
- Zoom Out: open Claude in Chrome
- Function: open the configured YouTube playlist URL in Chrome

## Files

- `vn11_bridge.swift`: HID bridge and button mapping logic
- `VN11BridgeRuntime`: generated runtime executable from `vn11_bridge.swift`
- `VN11BridgeMenu.swift`: menu-bar indicator and refresh/reconnect UI
- `com.kobe.vn11-bridge.plist`: LaunchAgent definition for starting the bridge at login
- `install_launch_agent.sh`: install and start the LaunchAgent
- `start_vn11_bridge.sh`: start the bridge through launchd when installed
- `stop_vn11_bridge.sh`: stop launchd and clear stale bridge state
- `run_vn11_bridge_forever.sh`: keep the bridge alive and restart it if it exits
- `reconnect_vn11.sh`: restart the bridge and open Bluetooth Settings if VN11 is offline
- `focus_codex.sh`, `open_*.sh`: per-button actions
- `build_and_install.sh`: compile bridge/menu, install the runtime, and install the menu app

## Build And Install

```zsh
cd "/Users/kobe/Documents/Kobe Life/vn11-bridge"
./build_and_install.sh
open "$HOME/Applications/VN11 Bridge Menu.app"
```

The install script copies runtime files to:

```text
~/Library/Application Support/VN11Bridge
```

The LaunchAgent runs from that Application Support directory instead of
`~/Documents`. This avoids macOS Documents privacy blocking launchd from opening
the bridge scripts.

The install script writes the runtime path to:

```text
~/.config/vn11-bridge/workdir
```

The menu app reads that file. On launch it only displays status; the LaunchAgent
owns starting the bridge. Clicking `VN11 Off` runs `reconnect_vn11.sh`.

Input Monitoring should authorize `VN11BridgeRuntime`. Older entries named
`vn11_bridge` came from earlier builds that ran out of the repo directory and
can be removed from Privacy & Security once `VN11BridgeRuntime` is present.
The left-button focus-history feature also needs Accessibility permission for
`VN11BridgeRuntime`; without it, Left safely falls back to `Command + Tab`.
If the status detail says `input_monitoring_required 0xe00002e2`, toggle
`VN11BridgeRuntime` off and on under Privacy & Security > Input Monitoring.

## Karabiner Setup

Karabiner should ignore VN11 so the Swift bridge is the only mapper.

The important identifiers are:

- Vendor ID: `1452` / `0x05ac`
- Product ID: `544` / `0x0220`
- Product: `VN11`

In `~/.config/karabiner/karabiner.json`, keep VN11 ignored for both consumer
and keyboard services:

```json
{
  "identifiers": {
    "is_consumer": true,
    "product_id": 544,
    "vendor_id": 1452
  },
  "ignore": true
}
```

```json
{
  "identifiers": {
    "is_keyboard": true,
    "product_id": 544,
    "vendor_id": 1452
  },
  "ignore": true
}
```

Do not keep old Karabiner `VN11 shutter -> focus Codex` rules enabled. They can
fight the bridge and make shutter/volume behavior look wrong.

## Recovery Playbook

1. If the menu says `VN11 Off`, click it once to run `reconnect_vn11.sh`.
2. If Bluetooth Settings opens, power-cycle VN11 and reconnect it there.
3. If VN11 was forgotten and re-paired, rerun `./build_and_install.sh`.
4. Check HID visibility with:

```zsh
ioreg -r -c IOHIDDevice -l | awk '/"Product" = "VN11"/ { found = 1 } END { if (found) print "VN11 HID connected"; else print "VN11 HID missing" }'
```

5. Check bridge logs with:

```zsh
tail -n 80 "$HOME/Library/Application Support/VN11Bridge/vn11_bridge.log"
```

6. Check bridge status with:

```zsh
cat "$HOME/Library/Application Support/VN11Bridge/vn11_bridge.status"
```
