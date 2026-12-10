# Kobe Workstation

Kobe Workstation is for people who work across several Macs and displays every
day. You might edit code on a MacBook, leave a build running on a Mac mini, and
keep a terminal session open on a second monitor. The console shows how your
displays and macOS Spaces are arranged. Move the pointer to the other Mac and
your configured mouse buttons and VN11 remote shortcuts follow it.

**适合谁用**　如果你常年在多台 Mac、多块屏幕之间工作，比如在 MacBook 上写代码、
在 Mac mini 上跑构建，又在另一块屏幕查看终端，这套工具就是为这样的桌面准备的。
你可以查看各台 Mac 的屏幕和桌面，让同一套鼠标侧键和遥控器操作跟着指针走。

Start with the [Console guide](console/README.md) to build the Apple silicon
app and explore the desktop overview. For a first two-Mac setup, follow
[Setup](#setup) to pair a sender and receiver. The keyboard and pointer move
between Macs through Apple’s Universal Control. The workstation bridge routes
the extra button actions.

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
| `mouse/hidpp.swift` | Reads a Logitech mouse's extra buttons directly (HID++), without Options+. |
| `config/mouse.default.conf` | Default button table for the mouse bridge. |
| `vn11/` | Lovely Remote, the VN11 bridge and menu-bar app, imported with history from `kkw-21/lovely-remote`. See `vn11/README.md` for mappings and recovery. |
| `setup_receiver.sh` | Installs the receiver on the Mac without the remote. |
| `setup_sender.sh` | Configures the Mac with the remote and rebuilds its bridge. |
| `setup_mouse.sh` | Installs the mouse bridge. Run on both Macs. |
| `menu/workstation_menu.swift` | Kobe Workstation menu-bar app: status and controls for everything above. |
| `setup_menu.sh` | Installs the menu-bar app. Run on both Macs. |
| `menu/desk.swift` | Reads this Mac's displays and Mission Control desktops and reports both Macs' to the TRMNL board. |
| `update.sh` | Rebuilds and restarts everything this Mac runs. |
| `autoupdate.sh`, `setup_update.sh` | Keeps each Mac at the newest commit by itself. |
| `test/` | `desk_link.sh` and `autoupdate.sh`: checks that run on one Mac without touching the installed bridges. |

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

## Updating

After the first manual update, both Macs keep themselves current. Every five
minutes (and at login) `autoupdate.sh` fetches `origin/main`, fast-forwards the
checkout, and rebuilds what changed. So the way to update the other Mac is to
push:

```zsh
git push          # the other Mac installs it within five minutes
```

The commit each Mac runs shows in `menu.status` (`ver=`) and, per Mac, on the
TRMNL board's control panel. What the updater did is in
`~/Library/Application Support/KobeWorkstation/update.log`, and it posts a
notification when it updates, fails, or holds an update.

Rules it follows:

- A checkout with uncommitted edits is left alone: no pull, no rebuild.
- Changes confined to the menu app (`menu/`, `setup_menu.sh`) rebuild only the
  menu, which holds no privacy grant.
- Any other change rebuilds everything, but only on a Mac that signs with a
  real identity. A Mac without a signing certificate builds ad-hoc, and an
  ad-hoc build loses its Accessibility grant on every rebuild; there the update
  is **held** until someone runs it by hand and renews the grant:

  ```zsh
  cd ~/kobe-workstation && git pull --ff-only && ./update.sh
  ```

  Installing the same Developer ID certificate on that Mac removes the hold for
  good.
- A commit that fails to build is tried once; the next commit is tried again.

To update by hand at any time, run the same line as above. To stop automatic
updates on a Mac: `launchctl bootout gui/$UID/com.kobe.workstation.update`.

## TRMNL board

The [TRMNL board](https://github.com/kkw-21/trmnl-board) (an e-ink dashboard
with a web control panel) shows every display and Mission Control desktop of
both Macs. This repo feeds it:

- Each menu app reads its own Mac every three seconds (`menu/desk.swift`).
- The sender's menu asks the receiver's for its reading over the peer link (a
  `desk` request on the menus' channel, authenticated like everything else).
- The sender's menu posts both readings to the board, which runs on the sender
  Mac, at `http://127.0.0.1:4317/api/board/machine`. Set `board_url` in
  `peer.conf` if the board listens elsewhere.

Nothing is configured on the receiver, and the board is not reachable from the
network for this. If the board is not running, the posts fail quietly. Quitting
the menu app stops the reports; the board then shows the last reading as
offline.

### Account usage

The board also shows how much of each coding-agent subscription is left and
when it resets. Every five minutes each menu app asks the agents signed in on
its Mac, with their own commands (`menu/usage.swift`):

- Claude Code: `claude -p /usage` (answered without a model request)
- Codex: `codex app-server` (`account/rateLimits/read`)

Both answer from the vendor's servers, so a figure is current whichever device
used the account. No token is read or sent by this repo; each tool uses its
own sign-in. The readings ride along with the desk reading, so the receiver's
accounts reach the board the same way its desktops do, and a new sign-in shows
up on the board by itself.

A second account of the same tool on one Mac lives in a directory of its own
and is read from then on:

```zsh
CODEX_HOME=~/.codex-pro codex login            # any name after ~/.codex-
CLAUDE_CONFIG_DIR=~/.claude-team claude        # then /login; any name after ~/.claude-
```

```zsh
./test/usage.sh live     # what this Mac would report
```

## Mouse buttons

Logi Options+ only acts on the Mac the mouse is physically connected to, and it
runs every custom button's action on that Mac wherever the pointer is. Logitech
documents this: under Universal Control the second computer behaves as if
Options+ were not installed, and Flow cannot run alongside Universal Control.

The mouse bridge replaces Options+ for the buttons. It speaks the mouse's own
protocol (HID++, `mouse/hidpp.swift`): it asks the mouse to report its extra
buttons instead of handling them itself, then runs each button's action on
whichever Mac has the pointer, over the same peer link as the remote (its own
UDP port, 47812).

Options+ must not be running on the Mac the mouse is connected to. It claims
the same buttons, so while its agent is running the bridge stands down and
touches nothing; quit Options+ and the bridge takes over within a few seconds.
Nothing is written into the mouse: after a power cycle with no bridge running,
the mouse behaves as it does out of the box.

```zsh
./setup_mouse.sh     # on both Macs, after the receiver/sender setup
```

Then enable `MouseBridge` under Accessibility on each Mac. Buttons and actions
live in `~/.config/kobe-workstation/mouse.conf`, one copy per Mac:

```
back         = key:cmd+c
mode_shift   = oskey:cmd+ctrl+shift+4
middle_tap   = none                 # wheel click alone does nothing
middle_left  = oskey:ctrl+right     # hold the wheel click and move left
dpi.b042     = 1900                 # pointer resolution for one model
haptic_tap   = view:desktops        # MX Master 4 thumb panel
swipe.mm     = 8                    # travel that makes a hold a swipe
pulse.switch_screen = 4             # haptic tick when the pointer changes display
```

`view:desktops` opens Mission Control with the pointer in place. Press it again to close
the overview, or move to the desktops bar to expand the previews. `view:windows` and `view:desktop` show the front app's
windows and the bare desktop. On an MX Master 4 the bridge can also drive the
haptic motor: `pulse.swipe` and `pulse.other_mac` (a press that ran on the
other Mac) take a pattern number from 0 to 14.

Button names: `back`, `forward`, `mode_shift` (behind the wheel), `gesture`
(thumb rest), `middle` (wheel click), `haptic` (MX Master 4 thumb panel). A
button that is not listed keeps what the mouse does by itself. Only the
directions listed for a button count as swipes: with `haptic_left` and
`haptic_right` but no `_up` or `_down`, a press that slips up or down still
runs `haptic_tap`. Edits apply within a few seconds. Test without the mouse:

```zsh
./WorkstationPeer --mouse send back
```

What leaving Options+ gives up: its smooth scrolling, SmartShift and haptic
settings screens, the Actions Ring, per-app button profiles and the battery
readout. Pointer resolution is covered by `dpi` above. Movement, clicks and
scrolling cross through Universal Control as before.

Only Bluetooth mice are handled; one behind a Bolt or Unifying receiver is
ignored. The older table format (`back = <placeholder> -> <action>`, with
Options+ sending the placeholder shortcut) is still understood.

- Verified on one Mac over the loopback path: accept, decline, wrong secret,
  and unreachable peer.
- Not yet verified across two Macs: that the sender's cursor really stays
  still while Universal Control has the pointer on the other Mac. `probe` is
  the test for this.
- Mouse bridge: verified on an MX Master 4 SE that the mouse accepts the
  setup and reports back, forward, mode_shift, gesture and middle to the
  bridge. Not yet verified: real presses end to end, an MX Master 3S, and
  the setup surviving the mouse sleeping or reconnecting.

## Adding another device

Compile `shared/peer_link.swift` into the device's bridge, call
`peerForward(button:)` before running an action and skip the action when it
returns `true`, and call `peerLinkStart` with a closure that runs an action by
name. `vn11/vn11_bridge.swift` (`RemoteAction`, `dispatch`, `performLocal`) is
the working example.

## Echo 账户与双机会话

[在配对的另一台 Mac 上更新、登录并验证 Ticket 绑定](ECHO-PEER-UPDATE.md)。

## License

Kobe Workstation source code is available under the [MIT License](LICENSE.md).
The adapted noswoosh code retains its [original MIT notice](menu/licenses/noswoosh.txt).
