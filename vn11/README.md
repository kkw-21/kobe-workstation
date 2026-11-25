# Lovely Remote

macOS Bluetooth input bridge and menu-bar controller, currently supporting the
VN11 Bluetooth camera remote.

Lovely Remote continues Kobe's existing VN11 Bridge project and its Git history:
[kkw-21/lovely-remote](https://github.com/kkw-21/lovely-remote).
The remote
appears as a Bluetooth Low Energy HID device and sends consumer/digitizer
reports that Karabiner does not handle reliably by itself, so the main mapping
lives in `vn11_bridge.swift`.

Buttons follow the mouse across two Macs: each press is first offered to the Mac
the pointer is on (see the repository README and `shared/peer_link.swift`). With
no `~/.config/kobe-workstation/peer.conf`, the bridge behaves as a purely local
mapper, exactly as before.

## Naming And Compatibility

The project and menu-bar app are named **Lovely Remote**. `VN11` remains the
hardware's Bluetooth/HID product name and must not be changed in device matching.
The existing source filenames, `VN11BridgeRuntime`, bundle/signing identifiers,
LaunchAgent label, runtime directory and config paths remain stable so existing
permissions, key mappings and process-management scripts continue to apply.
The installer moves the legacy `VN11 Bridge Menu.app` to `Lovely Remote.app` when
the new app path does not already exist. Quit the old menu instance before
opening the rebuilt app; the runtime is managed separately by launchd.

## Current Mapping

- OK (configurable from the menu-bar app):
  - Typeless mode: `Right Control`
  - Codex mode: `Control + Q`
- Right: `Enter`
- Right double-click: type `/compact` into the focused input (no Enter; a single Right then submits it)
- Left: `Command + W`
- Up: `Command + N` in the current app
- Up double-click: open or activate Google Chrome (`com.google.Chrome`)
- Down: `Backspace` (macOS backward Delete, key code 51)
- Down double-click: open Reframed’s recording chooser (Display / Window / Area); select what to record yourself
- Shutter: focus Codex and click its current input area
- Zoom In (formerly Gemini): send `Command + .` (Command + period) directly,
  without switching apps.
- Zoom Out: focus Claude Desktop and focus its current prompt via Accessibility
- Function single-click: `Command + [` in the current app
- Function double-click: `Command + Control + Return`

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
- `vn11_connect.swift` / `VN11Connect`: poke the VN11 Bluetooth connection before reconnecting the bridge
- `focus_codex.sh`, `focus_claude_prompt.swift`, `open_*.sh`: per-button actions
- `focus_codex_prompt.swift`: finds the current Codex/ChatGPT composer by Accessibility,
  using bundle ID `com.openai.codex` rather than a display/process name or fixed coordinates
- `open_gemini.sh`: installed runtime's Zoom In entry point; sends `Command + .`
  and records dispatches in `zoom_in_shortcut.log`
- `toggle_claude_dictation.sh`: legacy Claude dictation helper, no longer bound to Zoom In
- `build_and_install.sh`: compile bridge/menu, install the runtime, and install the menu app

## Build And Install

```zsh
git clone git@github.com:kkw-21/kobe-workstation.git
cd kobe-workstation/vn11
./build_and_install.sh
open "$HOME/Applications/Lovely Remote.app"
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
Reconnect first pokes the VN11 Bluetooth address with `VN11Connect`, which helps
when macOS shows the HID device but it has not started emitting input reports.

The menu's **OK Button Mode** submenu switches the OK button immediately without
rebuilding or restarting the runtime. The selection is stored in
`~/.config/vn11-bridge/ok_mode` and persists across restarts. New installs default
to Typeless mode; an existing selection is preserved during later installs.

Input Monitoring should authorize `VN11BridgeRuntime`. Older entries named
`vn11_bridge` came from earlier builds that ran out of the repo directory and
can be removed from Privacy & Security once `VN11BridgeRuntime` is present.

## Process Management

Exactly one `VN11BridgeRuntime` process may run at a time, and the LaunchAgent
(`com.kobe.vn11-bridge` → `run_vn11_bridge_forever.sh`) is its only owner. Two
runtimes race for the HID seize: whichever wins handles input, and killing the
wrong one leaves the remote dead until a restart.

Guards against duplicates:

- The supervisor kills any runtime it does not own before starting its child.
- `start_vn11_bridge.sh` treats more than one live runtime as unhealthy and
  restarts cleanly instead of reporting "already running".
- `install_launch_agent.sh` removes stray `VN11BridgeRuntime` / `vn11_bridge`
  **Login Items** — a login item pointing at the runtime binary silently
  launches an unmanaged duplicate at every login. Never add the runtime to
  System Settings → Login Items; only `Lovely Remote` belongs there.

If the remote goes dead, check `vn11_bridge.status` in the Application Support
directory: a stale `timestamp` means the surviving process does not hold the
seize — run `reconnect_vn11.sh` to restart and re-seize.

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

1. If the menu says `Lovely Remote Off`, click it once to run `reconnect_vn11.sh`.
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
