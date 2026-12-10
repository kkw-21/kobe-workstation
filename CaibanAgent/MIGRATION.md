# Switching this Mac to CaibanAgent

CaibanAgent replaces MouseBridge, VN11BridgeRuntime / LovelyRemoteReceiver and the menu-bar
bridge (KobeWorkstationMenu). Nothing below is done for you; `D=gui/$(id -u)` in every command.

## Before
1. Build: `./CaibanAgent/build.sh` (prints the signed binary's path; installs nothing).
2. Install as a new file, then rename:
   `mkdir -p ~/Library/Application\ Support/Caiban && cd ~/Library/Application\ Support/Caiban`
   `cp <built>/CaibanAgent CaibanAgent.new && mv -f CaibanAgent.new CaibanAgent`
3. Read-only check, safe while the old bridges run: `./CaibanAgent --self-test`
4. Optional `agent.conf` in that folder (key = value): `mouse = off` or `vn11 = off` to move one
   device at a time; `peer_bind` (below); `legacy_board_inbox = on` so the board's
   `KobeWorkstationMenu --board-space …` keeps working until the console talks to the hub.

## Switch over (in this order)
1. Updater first, or it reinstalls and restarts the old bridges within five minutes:
   `launchctl bootout $D/com.kobe.workstation.update`
2. Menu bridge (stops the 3 s reads and the POSTs to the board; two copies may be running):
   `launchctl bootout $D/com.kobe.workstation.menu; pkill -f 'MacOS/KobeWorkstationMenu$'`
3. Lovely Remote menu (it can restart the old remote bridge): `pkill -x VN11BridgeMenu`
4. Mouse bridge: `launchctl bootout $D/com.kobe.workstation.mouse`
5. Remote: `~/Library/Application\ Support/VN11Bridge/stop_vn11_bridge.sh`
   (boots out `com.kobe.vn11-bridge`, stops its restart loop and the runtime).
   On a Mac without the remote instead: `launchctl bootout $D/com.kobe.workstation.receiver`
6. Nothing old may be left: `pgrep -lf 'MouseBridge|VN11BridgeRuntime|LovelyRemoteReceiver|KobeWorkstationMenu'`
   must print nothing. Two readers of the mouse run every press twice; the remote can only be
   held by one process (the agent retries every 15 s until it gets it).
7. `sed "s|__HOME__|$HOME|g" CaibanAgent/launchd/com.caiban.agent.plist > ~/Library/LaunchAgents/com.caiban.agent.plist`
   `launchctl bootstrap $D ~/Library/LaunchAgents/com.caiban.agent.plist`
8. System Settings > Privacy & Security: enable CaibanAgent under Accessibility and Input
   Monitoring (it is a new program to macOS; the old grants do not carry over), and Screen
   Recording if window titles are wanted. Allow the System Events prompt at the first desktop
   shortcut. Then `launchctl kickstart -k $D/com.caiban.agent`.
9. `tail -f ~/Library/Application\ Support/Caiban/agent.log`: expect `hid++: … reading back forward …`,
   `Listening to VN11`, and no `cannot open` / `seize_open_failed`. Press every button once.

## Other Macs (peer link)
Wire format and ports are unchanged, so Macs can be switched one at a time. A receiving Mac no
longer listens on every interface: with no setting it binds loopback only and other Macs cannot
reach it. On each receiver put its own private-network address in agent.conf, e.g. Tailscale:
`peer_bind = 100.x.y.z` (from `tailscale ip -4`), and on the sender point `peer_host` in
`~/.config/kobe-workstation/peer.conf` (and `accessory-peers/*.conf`) at that address or its
MagicDNS name. `peer_bind = any` is the old behaviour. The agent waits for the address to exist.

## What still reads the old files
Until the hub sends `config.apply`, the agent follows `mouse.conf`, `buttons.conf` and `ok_mode`
as they change, so the console's input editor keeps working. After that the hub's copy
(`Caiban/config/*.json`) wins. The console's status rows (`*.status`, `last-*-route`) go stale:
that state now goes to the hub as events.

## Roll back
1. `launchctl bootout $D/com.caiban.agent` and wait for `pgrep -x CaibanAgent` to print nothing.
2. `launchctl bootstrap $D ~/Library/LaunchAgents/com.kobe.workstation.mouse.plist`
3. `~/Library/Application\ Support/VN11Bridge/start_vn11_bridge.sh`
   (receiver Mac: `launchctl bootstrap $D ~/Library/LaunchAgents/com.kobe.workstation.receiver.plist`)
4. `launchctl bootstrap $D ~/Library/LaunchAgents/com.kobe.workstation.menu.plist`; open Lovely Remote.
5. `launchctl bootstrap $D ~/Library/LaunchAgents/com.kobe.workstation.update.plist`
The old bridges read only `~/.config`, which the agent never writes, so they come back as they were.
Remove `~/Library/LaunchAgents/com.caiban.agent.plist` so the agent does not start at next login.
