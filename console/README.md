# Workstation Console

A SwiftUI desktop app for the four-Mac workspace. Build for Apple silicon on macOS with Xcode command-line tools using `./console/build.sh`. The default product is `.build/console/Workstation Console.app`. The build uses the repository signing identity when available, signs the bundled task executable before the app, and verifies the bundle. The minimum deployment target is macOS 14.

## Operation

Select a Mac, choose a task, and click Run. The selected task is sent once with a UUID. The console follows log pages and reloads the target’s run history when opened again. Local runs use the included helper; on Max, a running TRMNL Dashboard also indexes new submissions. Starbase and Marina use Max’s existing loopback Dashboard and per-user SSH connections. The SSH login button opens the same interactive Terminal login used by the Dashboard. Echo provides a Swift desktop report and a Screen Sharing shortcut from Max.

The local window preview uses ScreenCaptureKit only when the user opens the picker. Select a window and click Capture. Screen recording consent belongs to the user and is required per device. For a remote desktop, Screen Sharing opens the selected Mac in Apple’s client. Wrap tasks use the project’s test/build scripts and require its dependencies; the folder button sets that Mac’s project path.

## Recover input after a Console upgrade

Quit any running copy of Workstation Console and open the current installation in Applications. On the affected Mac, open **输入设备 → 安装或更新本机外设服务**. The installer copies the signed mouse and VN11 helpers from the open app, preserves existing button mappings, and starts or restarts both login agents. Reopening the Console window alone leaves those agents running independently.

For a per-user installation, run these read-only checks in Terminal. Each comparison prints a confirmation when the installed helper matches the app bundle.

```sh
helpers="$HOME/Applications/Workstation Console.app/Contents/Helpers"
support="$HOME/Library/Application Support"
cmp "$helpers/MouseBridge" "$support/KobeWorkstation/MouseBridge" && echo "MouseBridge matches"
cmp "$helpers/VN11BridgeRuntime" "$support/VN11Bridge/VN11BridgeRuntime" && echo "VN11BridgeRuntime matches"
launchctl print "gui/$(id -u)/com.kobe.workstation.mouse" | grep 'state = running'
launchctl print "gui/$(id -u)/com.kobe.vn11-bridge" | grep 'state = running'
```

On Starbase, move the pointer into a blank text field, click, and type a character to check Universal Control. Press a mapped mouse button and the VN11 OK button separately and verify their configured actions in the intended app. If either action fails, compare the press time with `mouse.log` beside MouseBridge or `vn11_bridge.launchd.log` beside VN11BridgeRuntime. A receiver log entry confirms arrival on Starbase. The visible action confirms delivery to the target app.

## Integrated Dashboard on Max (0.2.0)

The native sidebar opens the existing local Dashboard inside a persistent WebKit view at 127.0.0.1:4317. Overview, daily tasks, display layout, per-device desktops and e-ink use the M3 Dashboard data. The desktop report uses the existing Swift refresh-desks collector on Max and the authenticated peer bridge to Echo. Viewing, hovering, focusing, switching a Space and refreshing metadata never request a desktop image. The Preview button issues an explicit request for the current Space. Machines with only the remote task runner show their logs and a separate waiting state for desktop telemetry.

The companion Dashboard frontend must include the console panel layout and click-only preview changes. The native input device pane reads the running Workstation bridge status and existing mapping files. Selecting a sidebar item does not reroute input. The original service and command-line worker retain their own identities.

## Live desktops (0.3.0)

On the M3, select Starbase or Marina to switch the external display to its bound ordinary Space and open or focus that mini’s Apple Screen Sharing window. The initial suggestions are the second and third ordinary Spaces on the sole external display. Change them with the desktop picker, or disable automatic opening to use the task panel without switching. Bindings persist by physical display UUID and Space UUID. A disconnected monitor, deleted Space, ambiguous monitor, or conflicting binding requires a new explicit selection.

Install the matching signed Workstation menu bridge (setup_menu.sh) as well as Console. Placement uses the local menu’s existing Accessibility-enabled Space handler. It verifies the target viewer window, display bounds, Space membership and focused window. Apple Screen Sharing handles authentication and the live video directly. Starbase requests Standard with zero virtual displays to preserve its physical Dell. Marina requests High Performance with one virtual display. A switch focuses the selected host; macOS can require sign-in or a session handoff. Only a viewer window is closed; tasks on a mini continue running.

The rate beside a binding is the physical monitor refresh capability. The connection label reflects the native viewer when it can be identified. Neither reports measured delivered FPS. Apple's High Performance mode supports up to 60 fps per active session and recommends a low-latency wired network. The live path does not call the Dashboard snapshot APIs.

Starbase's physical console defaults to Universal Control for keyboard and mouse. Workstation verifies Observe mode in the local Screen Sharing viewer before reporting placement. To control from the M3 viewer instead, select that input entry and reopen the live desktop. The policy is applied on open, and users can change the viewer toolbar manually during a session. Marina's virtual-display input mode remains managed by Apple Screen Sharing.
