import AppKit
import Foundation

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private var statusMenuItem: NSMenuItem!
    private var statusMenu: NSMenu!
    private var typelessModeMenuItem: NSMenuItem!
    private var codexModeMenuItem: NSMenuItem!
    private var isHealthy = false

    private var defaultWorkdir: String {
        "\(NSHomeDirectory())/Library/Application Support/VN11Bridge"
    }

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

    private var okModeConfigPath: String {
        "\(NSHomeDirectory())/.config/vn11-bridge/ok_mode"
    }

    private struct BridgeStatus {
        let bridgeRunning: Bool
        let vn11Connected: Bool
        let bridgeSeized: Bool
        let bridgeStatusPidAlive: Bool
        let detail: String

        var healthy: Bool {
            bridgeRunning && vn11Connected && bridgeSeized && bridgeStatusPidAlive
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        FileManager.default.changeCurrentDirectoryPath(workdir)

        statusItem.button?.toolTip = "Lovely Remote"
        statusItem.button?.target = self
        statusItem.button?.action = #selector(statusButtonClicked)
        statusItem.button?.sendAction(on: [.leftMouseUp])

        let menu = NSMenu()
        statusMenu = menu
        statusMenuItem = NSMenuItem(title: "Status: checking...", action: nil, keyEquivalent: "")
        menu.addItem(statusMenuItem)
        menu.addItem(NSMenuItem.separator())
        let okModeMenu = NSMenu()
        typelessModeMenuItem = NSMenuItem(title: "Typeless — Right Control", action: #selector(selectTypelessMode), keyEquivalent: "")
        codexModeMenuItem = NSMenuItem(title: "Codex — Control + Q", action: #selector(selectCodexMode), keyEquivalent: "")
        okModeMenu.addItem(typelessModeMenuItem)
        okModeMenu.addItem(codexModeMenuItem)
        let okModeMenuItem = NSMenuItem(title: "OK Button Mode", action: nil, keyEquivalent: "")
        okModeMenuItem.submenu = okModeMenu
        menu.addItem(okModeMenuItem)
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "Refresh / Reconnect", action: #selector(refreshBridge), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Open Bluetooth Settings", action: #selector(openBluetoothSettings), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Start", action: #selector(startBridge), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Stop", action: #selector(stopBridge), keyEquivalent: ""))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "Open Log", action: #selector(openLog), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Open Folder", action: #selector(openFolder), keyEquivalent: ""))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "Quit Menu App", action: #selector(quit), keyEquivalent: ""))

        for item in menu.items {
            item.target = self
        }
        typelessModeMenuItem.target = self
        codexModeMenuItem.target = self

        updateOkModeMenu()
        updateStatus()
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            self?.updateStatus()
        }
    }

    private func shell(_ command: String) -> String {
        let task = Process()
        let pipe = Pipe()
        task.executableURL = URL(fileURLWithPath: "/bin/zsh")
        task.arguments = ["-lc", command]
        task.currentDirectoryURL = URL(fileURLWithPath: workdir)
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
        let output = shell("""
        if pgrep -x VN11BridgeRuntime >/dev/null || pgrep -x vn11_bridge >/dev/null; then
          echo running
        else
          echo stopped
        fi
        """)
        return output.contains("running")
    }

    private func bridgeStatusFields() -> [String: String] {
        let statusPath = "\(workdir)/vn11_bridge.status"
        guard let contents = try? String(contentsOfFile: statusPath, encoding: .utf8) else {
            return [:]
        }

        var fields: [String: String] = [:]
        for line in contents.split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            fields[parts[0]] = parts[1]
        }
        return fields
    }

    private func isPidRunning(_ pidString: String?) -> Bool {
        guard let pidString, Int32(pidString) != nil else {
            return false
        }

        let escapedPid = pidString.replacingOccurrences(of: "'", with: "'\\''")
        let output = shell("kill -0 '\(escapedPid)' 2>/dev/null && echo alive || echo dead")
        return output.contains("alive")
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
        let fields = bridgeStatusFields()
        let statusPidAlive = isPidRunning(fields["pid"])
        return BridgeStatus(
            bridgeRunning: isBridgeProcessRunning() || statusPidAlive,
            vn11Connected: isDeviceConnected("VN11"),
            bridgeSeized: fields["mode"] == "seize" && fields["device"] == "connected",
            bridgeStatusPidAlive: statusPidAlive,
            detail: fields["detail"] ?? "no status"
        )
    }

    private func statusText(for status: BridgeStatus) -> String {
        if status.healthy {
            return "Status: On"
        }

        let bridgeText = status.bridgeRunning ? "bridge running" : "bridge stopped"
        let vn11Text = status.vn11Connected ? "VN11 connected" : "VN11 offline"
        let seizeText = status.bridgeSeized ? "HID seized" : "HID not seized"
        let pidText = status.bridgeStatusPidAlive ? "status pid alive" : "status pid stale"
        return "Status: Off (\(bridgeText), \(vn11Text), \(seizeText), \(pidText): \(status.detail))"
    }

    private func updateStatus() {
        let status = currentStatus()
        isHealthy = status.healthy
        statusItem.button?.attributedTitle = indicatorTitle(isHealthy: status.healthy)
        statusItem.button?.toolTip = status.healthy ? "Lovely Remote On - click for menu" : "Lovely Remote Off - click to refresh"
        statusMenuItem.title = statusText(for: status)
        updateOkModeMenu()
    }

    private func currentOkMode() -> String {
        guard let contents = try? String(contentsOfFile: okModeConfigPath, encoding: .utf8) else {
            return "typeless"
        }
        let mode = contents.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return mode == "codex" ? "codex" : "typeless"
    }

    private func updateOkModeMenu() {
        let mode = currentOkMode()
        typelessModeMenuItem?.state = mode == "typeless" ? .on : .off
        codexModeMenuItem?.state = mode == "codex" ? .on : .off
    }

    private func setOkMode(_ mode: String) {
        let configDirectory = (okModeConfigPath as NSString).deletingLastPathComponent
        do {
            try FileManager.default.createDirectory(atPath: configDirectory, withIntermediateDirectories: true)
            try "\(mode)\n".write(toFile: okModeConfigPath, atomically: true, encoding: .utf8)
            updateOkModeMenu()
        } catch {
            let alert = NSAlert()
            alert.messageText = "Could not change OK Button mode"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }

    @objc private func selectTypelessMode() {
        setOkMode("typeless")
    }

    @objc private func selectCodexMode() {
        setOkMode("codex")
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
            string: isHealthy ? "Lovely Remote On" : "Lovely Remote Off",
            attributes: [
                .foregroundColor: NSColor.labelColor,
                .font: NSFont.systemFont(ofSize: 13),
            ]
        ))
        return title
    }

    @objc private func statusButtonClicked() {
        updateStatus()

        if isHealthy {
            openStatusMenu()
            return
        }

        refreshBridge()
    }

    private func openStatusMenu() {
        statusItem.menu = statusMenu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    @objc private func refreshBridge() {
        statusItem.button?.attributedTitle = NSAttributedString(string: "● Lovely Remote Refresh", attributes: [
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
            cd '\(self.workdir)' && ./stop_vn11_bridge.sh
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
