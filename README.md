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
- Left: `Command + W`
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
- `VN11BridgeMenu.swift`: menu-bar indicator, battery display, and refresh/reconnect UI
- `start_vn11_bridge.sh`: start the bridge in a detached `screen` session
- `run_vn11_bridge_forever.sh`: keep the bridge alive
- `reconnect_vn11.sh`: restart the bridge and open Bluetooth Settings if VN11 is offline
- `focus_codex.sh`, `open_*.sh`: per-button actions
- `build_and_install.sh`: compile bridge/menu and install the menu app

## Build And Install

```zsh
cd "/Users/kobe/Documents/Kobe Life/vn11-bridge"
./build_and_install.sh
./start_vn11_bridge.sh
open "$HOME/Applications/VN11 Bridge Menu.app"
```

The install script writes the repo path to:

```text
~/.config/vn11-bridge/workdir
```

The menu app reads that file so the repo can be moved without editing Swift
source.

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

## Battery Display

The menu app tries to read VN11 battery percentage from macOS HID/IORegistry
properties such as `BatteryPercent` and `BatteryLevel`.

As of the current VN11 hardware/firmware observed here, macOS exposes the
device as BLE HID but does not expose a battery percentage. In that case the
menu shows:

```text
VN11 On Batt ?
```

If a future firmware/device revision exposes battery, the same menu will
automatically show `VN11 On 87%` or `VN11 Low 18%`.

## Recovery Playbook

1. If the menu says `VN11 Off`, click it once to run `reconnect_vn11.sh`.
2. If Bluetooth Settings opens, power-cycle VN11 and reconnect it there.
3. If VN11 was forgotten and re-paired, rerun `./build_and_install.sh` and
   `./start_vn11_bridge.sh`.
4. Check HID visibility with:

```zsh
ioreg -r -c IOHIDDevice -l | awk '/"Product" = "VN11"/ { found = 1 } END { if (found) print "VN11 HID connected"; else print "VN11 HID missing" }'
```

5. Check bridge logs with:

```zsh
tail -n 80 vn11_bridge.log
```
