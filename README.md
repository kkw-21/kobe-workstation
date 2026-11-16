# Kobe Workstation

One set of Bluetooth devices, several Macs, no re-pairing.

Every Bluetooth device stays paired with one main Mac. Keyboard and mouse
already reach the other Mac through Apple's Universal Control. This repo covers
what Universal Control does not carry: devices whose buttons are translated by
software on the main Mac, starting with the VN11 remote. Their actions follow
the mouse, so a button press lands on whichever Mac you are working on.

## Why this is needed

A keyboard sends standard key events, and Universal Control forwards those. A
remote such as the VN11 sends raw reports that a bridge on the main Mac seizes
and turns into actions (shortcuts, focusing an app, running a script). Those
actions run on the main Mac itself, so nothing reaches the second Mac.

## How it works

```
VN11 ──Bluetooth──▶ main Mac (sender)  ──UDP 47811──▶ second Mac (receiver)
                    reads the button                  runs the action if the
                    asks "is the mouse on you?"       mouse is on it
                    runs it locally otherwise
```

1. The bridge on the sender turns a press into a button name (`shutter`,
   `right_double`, ...).
2. It sends that name to the receiver along with how long ago its own cursor
   last moved.
3. The receiver compares that with its own cursor. Whichever Mac's cursor moved
   more recently has the mouse. If that is the receiver, it runs the action and
   says so; otherwise it declines.
4. On a decline, or no answer within 120 ms, the sender runs the action itself.
   After a missed answer it skips the receiver for 10 seconds, so a sleeping
   second Mac does not slow down local presses.

Only button names cross the network, never commands. Packets are signed with a
shared secret (HMAC-SHA256) and carry a timestamp and a one-time nonce, so
another device on the network cannot trigger or replay presses.

Both Macs run the same action table, so a button does the same thing on either.

## Layout

| Path | What it is |
|---|---|
| `shared/peer_link.swift` | The cross-Mac link: config, protocol, sender, receiver, mouse detection. No dependency on any one device. |
| `shared/peer_tool.swift` | `WorkstationPeer`, a command-line checker for the link. |
| `shared/actions.swift` | Runs one action line (`key:`, `oskey:`, `app:`, `url:`, `run:`). |
| `mouse/mouse_bridge.swift` | Mouse bridge: custom mouse buttons that follow the pointer. |
| `config/mouse.default.conf` | Default button table for the mouse bridge. |
| `vn11/` | Lovely Remote, the VN11 bridge and menu-bar app, imported with history from `kkw-21/lovely-remote`. See `vn11/README.md` for mappings and recovery. |
| `setup_receiver.sh` | Installs the receiver on the Mac without the remote. |
| `setup_sender.sh` | Configures the Mac with the remote and rebuilds its bridge. |
| `setup_mouse.sh` | Installs the mouse bridge. Run on both Macs. |
| `menu/workstation_menu.swift` | Kobe Workstation menu-bar app: status and controls for everything above. |
| `setup_menu.sh` | Installs the menu-bar app. Run on both Macs. |

## Setup

On the Mac **without** the remote:

```zsh
./setup_receiver.sh
```

Then enable `LovelyRemoteReceiver` under System Settings > Privacy & Security >
Accessibility. The receiver never opens Bluetooth or HID, so it cannot pull the
remote away from the main Mac.

On the Mac **with** the remote, using the host name the receiver printed:

```zsh
./setup_sender.sh Other-Mac.local
```

Paste the secret from the receiver's `~/.config/kobe-workstation/peer.conf`
when asked. This rebuilds the VN11 bridge; if the remote stops responding
afterwards, re-enable `VN11BridgeRuntime` under Input Monitoring.

## Mouse buttons

Logi Options+ only acts on the Mac the mouse is physically connected to, and it
runs every custom button's action on that Mac wherever the pointer is. Logitech
documents this: under Universal Control the second computer behaves as if
Options+ were not installed, and Flow cannot run alongside Universal Control.

The mouse bridge works around it without replacing Options+:

1. In Options+, each custom button is set to **Keyboard shortcut** and given a
   placeholder nobody types, such as `ctrl+opt+shift+cmd+1`.
2. `MouseBridge` swallows the placeholder, then runs the button's real action
   on whichever Mac has the pointer, over the same peer link as the remote
   (its own UDP port, 47812).

Pointer speed, SmartShift, scroll settings and battery status stay in Options+.
Movement, left/right/middle click and scrolling already cross through Universal
Control and are not touched.

```zsh
./setup_mouse.sh     # on both Macs, after the receiver/sender setup
```

Then enable `MouseBridge` under Accessibility on each Mac, and record the
placeholders in Options+. Buttons and actions live in
`~/.config/kobe-workstation/mouse.conf`, one copy per Mac:

```
back = ctrl+opt+shift+cmd+1 -> key:cmd+c
```

Edits apply within two seconds. Test without the mouse:

```zsh
./WorkstationPeer --mouse send back
```

If the mouse is ever connected straight to the second Mac (Easy-Switch), record
the same placeholders in that Mac's Options+ too; its bridge then runs them
locally.

## Menu bar

```zsh
./setup_menu.sh      # on both Macs
```

Adds a Kobe Workstation item to the menu bar and starts it at login. The same
app adapts to the Mac's role in `peer.conf`:

- A status panel with one card per Mac, sender on top. Each card shows the
  keyboard, mouse and remote on that Mac: which device is connected there or
  reaches it through Universal Control, whether the mouse bridge is on or
  lacks its Accessibility grant, and whether the remote bridge or receiver is
  running. Between the cards: whether the sender reaches the receiver, the
  round trip, and the last press delivered. The Mac with the pointer is marked.
- Restart, start and stop for each bridge, and **Restart Everything**.
- The mouse button table with **Edit Buttons...**, the OK button mode, logs,
  and shortcuts to the Accessibility settings and the config folder.

The icon is a display with a laptop. A dot on its corner means a bridge is
stopped (red) or lacks a permission or is restarting (orange).

The two menus tell each other their status over the peer link (UDP 47813, same
signing as the bridges), so a Mac's card reads "no report" until the menu is
installed and open on that Mac too. `KobeWorkstationMenu --snapshot out.png`
draws the panel into a file. Quitting the menu leaves the bridges
running. On the sender it sits beside the Lovely Remote item, which still works.

## Checking the link

```zsh
cd "$HOME/Library/Application Support/KobeWorkstation"
./WorkstationPeer probe          # once a second: who has the mouse
./WorkstationPeer send shutter   # one press, as if the remote sent it
```

`probe` prints three signals for this Mac (`cursor`, `session`, `hid`) and, on
the sender, the receiver's answer and where a press would go. Move the pointer
between the Macs while it runs. The signal in use must go quiet on the Mac you
left; `cursor` is the default. To switch, set `activity =` in `peer.conf` on
both Macs.

Logs: `receiver.log` in that folder on the receiver, `vn11_bridge.log` under
`~/Library/Application Support/VN11Bridge` on the sender.

## Status

- Verified on one Mac over the loopback path: accept, decline, wrong secret,
  and unreachable peer.
- Not yet verified across two Macs: that the sender's cursor really stays
  still while Universal Control has the pointer on the other Mac. `probe` is
  the test for this.
- Mouse bridge: the forwarded path is verified on one Mac. Catching the
  placeholder that Options+ sends has not been tested with a real mouse.

## Adding another device

Compile `shared/peer_link.swift` into the device's bridge, call
`peerForward(button:)` before running an action and skip the action when it
returns `true`, and call `peerLinkStart` with a closure that runs an action by
name. `vn11/vn11_bridge.swift` (`RemoteAction`, `dispatch`, `performLocal`) is
the working example.
