import AppKit
import Foundation

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let defaultWorkdir = "/Users/kobe/Documents/Kobe Life/vn11-bridge"
    private var statusMenuItem: NSMenuItem!
    private var statusMenu: NSMenu!
    private var isHealthy = false

    private var workdir: String {
        let configPath = "\(NSHomeDirectory())/.config/vn11-bridge/workdir"
        if let contents = try? String(contentsOfFile: configPath, encoding: .utf8) {
            let trimmed = contents.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }

        return defaultWorkdir
    }

    private struct BridgeStatus {
        let bridgeRunning: Bool
        let vn11Connected: Bool

        var healthy: Bool {
            bridgeRunning && vn11Connected
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem.button?.toolTip = "VN11 Bridge"
        statusItem.button?.target = self
        statusItem.button?.action = #selector(statusButtonClicked)
        statusItem.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])

        let menu = NSMenu()
        statusMenu = menu
        statusMenuItem = NSMenuItem(title: "Status: checking...", action: nil, keyEquivalent: "")
        menu.addItem(statusMenuItem)
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "Refresh / Reconnect", action: #selector(refreshBridge), keyEquivalent: "r"))
        menu.addItem(NSMenuItem(title: "Open Bluetooth Settings", action: #selector(openBluetoothSettings), keyEquivalent: "b"))
        menu.addItem(NSMenuItem(title: "Start", action: #selector(startBridge), keyEquivalent: "s"))
        menu.addItem(NSMenuItem(title: "Stop", action: #selector(stopBridge), keyEquivalent: "x"))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "Open Log", action: #selector(openLog), keyEquivalent: "l"))
        menu.addItem(NSMenuItem(title: "Open Folder", action: #selector(openFolder), keyEquivalent: "o"))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "Quit Menu App", action: #selector(quit), keyEquivalent: "q"))

        for item in menu.items {
            item.target = self
        }

        startBridge()
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            self?.updateStatus()
        }
    }

    private func shell(_ command: String) -> String {
        let task = Process()
        let pipe = Pipe()
        task.executableURL = URL(fileURLWithPath: "/bin/zsh")
        task.arguments = ["-lc", command]
        task.standardOutput = pipe
        task.standardError = pipe

        do {
            try task.run()
            task.waitUntilExit()
        } catch {
            return "Failed: \(error)"
        }

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return String(data: data, encoding: .utf8) ?? ""
    }

    private func isBridgeProcessRunning() -> Bool {
        let output = shell("pgrep -x vn11_bridge >/dev/null && echo running || echo stopped")
        return output.contains("running")
    }

    private func isDeviceConnected(_ productName: String) -> Bool {
        let hidOutput = shell("""
        ioreg -r -c IOHIDDevice -l 2>/dev/null | awk '
          /"Product" = "\(productName)"/ { found = 1 }
          END { if (found) print "connected" }
        '
        """)
        return hidOutput.contains("connected")
    }

    private func currentStatus() -> BridgeStatus {
        BridgeStatus(
            bridgeRunning: isBridgeProcessRunning(),
            vn11Connected: isDeviceConnected("VN11")
        )
    }

    private func statusText(for status: BridgeStatus) -> String {
        if status.healthy {
            return "Status: On"
        }

        let bridgeText = status.bridgeRunning ? "bridge running" : "bridge stopped"
        let vn11Text = status.vn11Connected ? "VN11 connected" : "VN11 offline"
        return "Status: Off (\(bridgeText), \(vn11Text))"
    }

    private func updateStatus() {
        let status = currentStatus()
        isHealthy = status.healthy
        statusItem.button?.attributedTitle = indicatorTitle(isHealthy: status.healthy)
        statusItem.button?.toolTip = status.healthy ? "VN11 On - right-click for menu" : "VN11 Off - click to refresh, right-click for menu"
        statusMenuItem.title = statusText(for: status)
    }

    private func indicatorTitle(isHealthy: Bool) -> NSAttributedString {
        let title = NSMutableAttributedString()
        title.append(NSAttributedString(
            string: "● ",
            attributes: [
                .foregroundColor: isHealthy ? NSColor.systemGreen : NSColor.systemRed,
                .font: NSFont.boldSystemFont(ofSize: 13),
            ]
        ))
        title.append(NSAttributedString(
            string: isHealthy ? "VN11 On" : "VN11 Off",
            attributes: [
                .foregroundColor: NSColor.labelColor,
                .font: NSFont.systemFont(ofSize: 13),
            ]
        ))
        return title
    }

    @objc private func statusButtonClicked() {
        updateStatus()

        if shouldOpenMenuForCurrentClick() {
            openStatusMenu()
            return
        }

        if !isHealthy {
            refreshBridge()
        }
    }

    private func shouldOpenMenuForCurrentClick() -> Bool {
        guard let event = NSApp.currentEvent else {
            return false
        }

        return event.type == .rightMouseUp || event.modifierFlags.contains(.option)
    }

    private func openStatusMenu() {
        statusItem.menu = statusMenu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    @objc private func refreshBridge() {
        statusItem.button?.attributedTitle = NSAttributedString(string: "● VN11 Refresh", attributes: [
            .foregroundColor: NSColor.systemOrange,
            .font: NSFont.systemFont(ofSize: 13),
        ])
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            _ = self.shell("cd '\(self.workdir)' && ./reconnect_vn11.sh")
            DispatchQueue.main.async {
                self.updateStatus()
            }
        }
    }

    @objc private func startBridge() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            _ = self.shell("cd '\(self.workdir)' && ./start_vn11_bridge.sh")
            DispatchQueue.main.async {
                self.updateStatus()
            }
        }
    }

    @objc private func stopBridge() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            _ = self.shell("""
            screen -S vn11_bridge -X quit 2>/dev/null || true
            pkill -x vn11_bridge 2>/dev/null || true
            pkill -f '\(self.workdir)/run_vn11_bridge_forever.sh' 2>/dev/null || true
            rm -rf /tmp/vn11_bridge_forever.lock 2>/dev/null || true
            """)
            DispatchQueue.main.async {
                self.updateStatus()
            }
        }
    }

    @objc private func openLog() {
        NSWorkspace.shared.open(URL(fileURLWithPath: "\(workdir)/vn11_bridge.log"))
    }

    @objc private func openFolder() {
        NSWorkspace.shared.open(URL(fileURLWithPath: workdir))
    }

    @objc private func openBluetoothSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.BluetoothSettings") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
