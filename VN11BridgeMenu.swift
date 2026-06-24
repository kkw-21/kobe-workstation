import AppKit
import Foundation
import IOKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let defaultWorkdir = "/Users/kobe/Documents/Kobe Life/vn11-bridge"
    private var statusMenuItem: NSMenuItem!
    private var batteryMenuItem: NSMenuItem!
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
        let batteryPercent: Int?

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
        batteryMenuItem = NSMenuItem(title: "Battery: checking...", action: nil, keyEquivalent: "")
        menu.addItem(statusMenuItem)
        menu.addItem(batteryMenuItem)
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
        let output = shell("screen -ls | grep -q '[.]vn11_bridge' && pgrep -x vn11_bridge >/dev/null && echo running || echo stopped")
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
            vn11Connected: isDeviceConnected("VN11"),
            batteryPercent: vn11BatteryPercent()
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

    private func batteryText(for status: BridgeStatus) -> String {
        guard status.vn11Connected else {
            return "Battery: unavailable (VN11 offline)"
        }

        guard let batteryPercent = status.batteryPercent else {
            return "Battery: unavailable (VN11 does not expose it)"
        }

        return "Battery: \(batteryPercent)%"
    }

    private func updateStatus() {
        let status = currentStatus()
        isHealthy = status.healthy
        statusItem.button?.attributedTitle = indicatorTitle(for: status)
        statusItem.button?.toolTip = tooltipText(for: status)
        statusMenuItem.title = statusText(for: status)
        batteryMenuItem.title = batteryText(for: status)
    }

    private func indicatorTitle(for status: BridgeStatus) -> NSAttributedString {
        let title = NSMutableAttributedString()
        let color = indicatorColor(for: status)
        title.append(NSAttributedString(
            string: "● ",
            attributes: [
                .foregroundColor: color,
                .font: NSFont.boldSystemFont(ofSize: 13),
            ]
        ))
        title.append(NSAttributedString(
            string: indicatorText(for: status),
            attributes: [
                .foregroundColor: NSColor.labelColor,
                .font: NSFont.systemFont(ofSize: 13),
            ]
        ))
        return title
    }

    private func indicatorColor(for status: BridgeStatus) -> NSColor {
        guard status.healthy else {
            return NSColor.systemRed
        }

        if let batteryPercent = status.batteryPercent, batteryPercent <= 20 {
            return NSColor.systemOrange
        }

        return NSColor.systemGreen
    }

    private func indicatorText(for status: BridgeStatus) -> String {
        guard status.healthy else {
            return "VN11 Off"
        }

        if let batteryPercent = status.batteryPercent {
            if batteryPercent <= 20 {
                return "VN11 Low \(batteryPercent)%"
            }

            return "VN11 On \(batteryPercent)%"
        }

        return "VN11 On Batt ?"
    }

    private func tooltipText(for status: BridgeStatus) -> String {
        if !status.healthy {
            return "VN11 Off - click to refresh, right-click for menu"
        }

        if let batteryPercent = status.batteryPercent {
            return "VN11 On - battery \(batteryPercent)% - right-click for menu"
        }

        return "VN11 On - battery unavailable - right-click for menu"
    }

    private func vn11BatteryPercent() -> Int? {
        batteryPercentFromHIDDevice() ?? batteryPercentFromHIDEventService()
    }

    private func batteryPercentFromHIDDevice() -> Int? {
        batteryPercentFromIOService(className: "IOHIDDevice")
    }

    private func batteryPercentFromHIDEventService() -> Int? {
        batteryPercentFromIOService(className: "AppleUserHIDEventService")
    }

    private func batteryPercentFromIOService(className: String) -> Int? {
        guard let matching = IOServiceMatching(className) else {
            return nil
        }

        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iterator) }

        while true {
            let service = IOIteratorNext(iterator)
            if service == 0 {
                break
            }
            defer { IOObjectRelease(service) }

            guard isVN11(service) else {
                continue
            }

            if let batteryPercent = firstIntProperty(
                service,
                keys: [
                    "BatteryPercent",
                    "BatteryPercentage",
                    "BatteryLevel",
                    "Battery",
                    "DeviceBatteryPercent",
                    "kBatteryPercent",
                ]
            ) {
                return min(max(batteryPercent, 0), 100)
            }
        }

        return nil
    }

    private func isVN11(_ service: io_registry_entry_t) -> Bool {
        let product = stringProperty(service, key: "Product")
        let vendorID = intProperty(service, key: "VendorID")
        let productID = intProperty(service, key: "ProductID")
        return product == "VN11" || (vendorID == 1452 && productID == 544)
    }

    private func firstIntProperty(_ service: io_registry_entry_t, keys: [String]) -> Int? {
        for key in keys {
            if let value = intProperty(service, key: key) {
                return value
            }
        }

        return nil
    }

    private func intProperty(_ service: io_registry_entry_t, key: String) -> Int? {
        guard let value = IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() else {
            return nil
        }

        if let number = value as? NSNumber {
            return number.intValue
        }

        if let string = value as? String {
            return Int(string.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        return nil
    }

    private func stringProperty(_ service: io_registry_entry_t, key: String) -> String? {
        guard let value = IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() else {
            return nil
        }

        return value as? String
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
