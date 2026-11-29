# Workstation Console

A SwiftUI desktop app for the four-Mac workspace. Build for Apple silicon on macOS with Xcode command-line tools using `./console/build.sh`. The default product is `.build/console/Workstation Console.app`. The build uses the repository signing identity when available, signs the bundled task executable before the app, and verifies the bundle. The minimum deployment target is macOS 14.

## Operation

Select a Mac, choose a task, and click Run. The selected task is sent once with a UUID. The console follows log pages and reloads the target’s run history when opened again. Local runs use the included helper; on Max, a running TRMNL Dashboard also indexes new submissions. Starbase and Marina use Max’s existing loopback Dashboard and per-user SSH connections. The SSH login button opens the same interactive Terminal login used by the Dashboard. Echo provides a Swift desktop report and a Screen Sharing shortcut from Max.

The local window preview uses ScreenCaptureKit only when the user opens the picker. Select a window and click Capture. Screen recording consent belongs to the user and is required per device. For a remote desktop, Screen Sharing opens the selected Mac in Apple’s client. Wrap tasks use the project’s test/build scripts and require its dependencies; the folder button sets that Mac’s project path.

## Integrated Dashboard on Max (0.2.0)

The native sidebar opens the existing local Dashboard inside a persistent WebKit view at 127.0.0.1:4317. Overview, daily tasks, display layout, per-device desktops and e-ink use the M3 Dashboard data. The desktop report uses the existing Swift refresh-desks collector on Max and the authenticated peer bridge to Echo. Viewing, hovering, focusing, switching a Space and refreshing metadata never request a desktop image. The Preview button issues an explicit request for the current Space. Machines with only the remote task runner show their logs and a separate waiting state for desktop telemetry.

The companion Dashboard frontend must include the console panel layout and click-only preview changes. The native input device pane reads the running Workstation bridge status and existing mapping files. Selecting a sidebar item does not reroute input. The original service and command-line worker retain their own identities.
