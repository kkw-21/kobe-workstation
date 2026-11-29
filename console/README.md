# Workstation Console

A SwiftUI desktop app for the four-Mac workspace. Build for Apple silicon on macOS with Xcode command-line tools using `./console/build.sh`. The default product is `.build/console/Workstation Console.app`. The build uses the repository signing identity when available, signs the bundled task executable before the app, and verifies the bundle. The minimum deployment target is macOS 14.

## Operation

Select a Mac, choose a task, and click Run. The selected task is sent once with a UUID. The console follows log pages and reloads the target’s run history when opened again. Local runs use the included helper; on Max, a running TRMNL Dashboard also indexes new submissions. Starbase and Marina use Max’s existing loopback Dashboard and per-user SSH connections. The SSH login button opens the same interactive Terminal login used by the Dashboard. Echo currently provides a Screen Sharing shortcut from Max.

The local window preview uses ScreenCaptureKit only when the user opens the picker. Select a window and click Capture. Screen recording consent belongs to the user and is required per device. For a remote desktop, Screen Sharing opens the selected Mac in Apple’s client. Wrap tasks use the project’s test/build scripts and require its dependencies; the folder button sets that Mac’s project path.
