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
| `vn11/` | Lovely Remote, the VN11 bridge and menu-bar app, imported with history from `kkw-21/lovely-remote`. See `vn11/README.md` for mappings and recovery. |
| `setup_receiver.sh` | Installs the receiver on the Mac without the remote. |
| `setup_sender.sh` | Configures the Mac with the remote and rebuilds its bridge. |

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

## Adding another device

Compile `shared/peer_link.swift` into the device's bridge, call
`peerForward(button:)` before running an action and skip the action when it
returns `true`, and call `peerLinkStart` with a closure that runs an action by
name. `vn11/vn11_bridge.swift` (`RemoteAction`, `dispatch`, `performLocal`) is
the working example.
