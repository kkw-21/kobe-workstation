// Space inventory: this Mac's displays, Mission Control desktops and the windows on them.
//
// THE one implementation. It replaces menu/desk.swift (`deskRead`, bound to CGS* at link time and
// tied to the main thread through NSScreen) and console/SpaceInventory.swift (a second reader of
// the same WindowServer tables, with window tiles). Everything that needs to know about Spaces -
// hub snapshots, answers to other Macs, Space actions, window placement - reads this.
//
// Desktops come from the WindowServer call Mission Control tools use (managed display spaces).
// It is private API (see PrivateAPI.swift) but needs no privacy grant. Geometry comes from
// CoreGraphics, so a reading can be taken on any thread; only display *names* are AppKit's, and
// those are cached (DisplayNames).

import AppKit
import ApplicationServices

/// "Max (4)" and "Max" are the same Mac: macOS appends a number when it sees
/// its own name on the network.
public func deskMachineName() -> String {
    if let fixed = AgentSettings.shared.machineName { return fixed }
    let raw = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
    return raw.replacingOccurrences(of: #"\s*\(\d+\)$"#, with: "", options: .regularExpression)
}

/// Display names are AppKit's (NSScreen, main thread). Refreshed at start and when screens change.
final class DisplayNames {
    static let shared = DisplayNames()
    private let lock = NSLock()
    private var names: [CGDirectDisplayID: String] = [:]

    func refresh() {
        let fresh: [CGDirectDisplayID: String] = onMain {
            var result: [CGDirectDisplayID: String] = [:]
            for screen in NSScreen.screens {
                if let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID {
                    result[number] = screen.localizedName
                }
            }
            return result
        }
        lock.lock(); names = fresh; lock.unlock()
    }

    func name(_ id: CGDirectDisplayID) -> String {
        lock.lock(); defer { lock.unlock() }
        return names[id] ?? (CGDisplayIsBuiltin(id) != 0 ? "Built-in Display" : "Display \(id)")
    }
}

struct ActiveDisplay {
    let id: CGDirectDisplayID
    let uuid: String
    let bounds: CGRect      // CoreGraphics: points, y growing downward, origin at the main display's top left
    var builtin: Bool { CGDisplayIsBuiltin(id) != 0 }
    var main: Bool { CGDisplayIsMain(id) != 0 }
}

func activeDisplays() -> [ActiveDisplay] {
    var count: UInt32 = 0
    guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
    guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
    return ids.prefix(Int(count)).compactMap { id in
        guard let cf = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() else { return nil }
        return ActiveDisplay(id: id, uuid: CFUUIDCreateString(nil, cf) as String, bounds: CGDisplayBounds(id))
    }
}

/// The display with this UUID, or with this number when the hub sends a CGDirectDisplayID.
func displayNumber(_ display: String) -> CGDirectDisplayID? {
    let displays = activeDisplays()
    if let match = displays.first(where: { $0.uuid == display }) { return match.id }
    if let number = UInt32(display), displays.contains(where: { $0.id == number }) { return number }
    return nil
}

func displayUUID(_ display: String) -> String? {
    let displays = activeDisplays()
    if displays.contains(where: { $0.uuid == display }) { return display }
    if let number = UInt32(display) { return displays.first { $0.id == number }?.uuid }
    return nil
}

// The first ordinary desktop can have an empty UUID. WindowServer supplies
// the same managed ID in Spaces and Current Space for that desktop.
private func deskSpaceID(_ space: [String: Any]) -> String? {
    if let uuid = space["uuid"] as? String, !uuid.isEmpty { return uuid }
    guard let id = (space["ManagedSpaceID"] ?? space["id64"]) as? NSNumber else { return nil }
    return "managed-\(id.stringValue)"
}

func windowID(_ el: AXUIElement) -> CGWindowID? { PrivateAPI.windowID(el) }

// A full-screen Space (type 4) lists its windows in TileSpaces: one tile for a
// full-screen app, two for Split View. Accessibility cannot confirm them: an
// app's AX window list leaves out its full-screen window while that Space is
// off screen, so such a Space was only recognised while it was the one in
// view. WindowServer lists the window with its owner on every Space, and
// needs no privacy grant for that.
// (The two lookups are parameters so the rule can be checked against fixture data.)
func fullscreenApps(_ space: [String: Any],
                    windowInfo: (CGWindowID) -> [String: Any]? = { (CGWindowListCopyWindowInfo([.optionIncludingWindow], $0) as? [[String: Any]])?.first },
                    appName: (pid_t) -> String? = { NSRunningApplication(processIdentifier: $0)?.localizedName }) -> [String] {
    guard (space["type"] as? NSNumber)?.intValue == 4 else { return [] }
    let listed = (space["TileLayoutManager"] as? [String: Any])?["TileSpaces"] as? [[String: Any]] ?? []
    return (listed.isEmpty ? [space] : listed).compactMap { tile -> String? in
        guard let pid = (tile["pid"] as? NSNumber)?.int32Value, pid > 0,
              let owner = ((tile["TileWindowID"] ?? tile["fs_wid"]) as? NSNumber)?.uint32Value, owner != 0,
              let info = windowInfo(owner),
              (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid else { return nil }
        let name = tile["appName"] as? String ?? appName(pid)
            ?? info[kCGWindowOwnerName as String] as? String
        return name.map { String($0.prefix(40)) }
    }
}

/// The Space showing on a display right now, straight from WindowServer.
func currentSpaceID(on display: String, main: Bool) -> String? {
    let rows = PrivateAPI.managedDisplaySpaces() ?? []
    let row = rows.first { entry in
        let id = entry["Display Identifier"] as? String
        return id == display || (main && id == "Main")
    }
    return (row?["Current Space"] as? [String: Any]).flatMap(deskSpaceID)
}

func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success else { return nil }
    return value
}

func children(_ element: AXUIElement) -> [AXUIElement] {
    attribute(element, "AXChildren") as? [AXUIElement] ?? []
}

func child(_ element: AXUIElement, _ id: String) -> AXUIElement? {
    children(element).first { attribute($0, "AXIdentifier") as? String == id }
}

// Newer macOS exposes mc.display on WindowManager, older versions under Dock's mc.
func overviewSections(_ dock: AXUIElement) -> [AXUIElement] {
    let manager = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.WindowManager")
        .first.map { AXUIElementCreateApplication($0.processIdentifier) }
    let modern = manager.map(children) ?? []
    let legacy = child(dock, "mc").map(children) ?? []
    return (modern + legacy).filter { attribute($0, "AXIdentifier") as? String == "mc.display" || attribute($0, "AXDisplayID") != nil }
}

// During entry/exit the full-display Dock surfaces can precede or outlive
// the AX tree. A normal Dock bar or tooltip occupies only part of a screen.
func deskOverviewVisible() -> Bool {
    let bounds = activeDisplays().map(\.bounds)
    let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
    let dockLevel = Int(CGWindowLevelForKey(.dockWindow))
    if windows.contains(where: { window in
        guard window[kCGWindowOwnerName as String] as? String == "Dock",
              let level = window[kCGWindowLayer as String] as? Int, [dockLevel, dockLevel - 2].contains(level),
              let box = window[kCGWindowBounds as String] as? [String: Any],
              let rect = CGRect(dictionaryRepresentation: box as CFDictionary) else { return false }
        return bounds.contains(rect)
    }) { return true }
    guard AXIsProcessTrusted(),
          let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else { return false }
    let element = AXUIElementCreateApplication(dock.processIdentifier)
    AXUIElementSetMessagingTimeout(element, 0.5)
    return overviewSections(element).contains {
        attribute($0, "AXIdentifier") as? String == "mc.display"
    }
}

/// The windows on each Space, keyed by the Space's managed ID. Uses the full window list: the
/// windows of a desktop that is not showing are off screen. Coordinates are thousandths of the
/// display, as the console's live map draws them.
private func windowTiles(_ frames: [UInt64: CGRect]) -> [UInt64: [[String: Any]]] {
    guard let windows = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], 0) as? [[String: Any]] else { return [:] }
    var result: [UInt64: [[String: Any]]] = [:]
    for window in windows.reversed() {
        guard window[kCGWindowLayer as String] as? Int == 0,
              let id = window[kCGWindowNumber as String] as? NSNumber,
              let owner = window[kCGWindowOwnerName as String] as? String,
              let box = window[kCGWindowBounds as String] as? [String: Any],
              let bounds = CGRect(dictionaryRepresentation: box as CFDictionary),
              bounds.width > 1, bounds.height > 1,
              let members = PrivateAPI.spaces(forWindows: [id]) else { continue }
        for member in members {
            guard let frame = frames[member.uint64Value] else { continue }
            let rect = bounds.intersection(frame)
            guard !rect.isEmpty else { continue }
            var tile: [String: Any] = [
                "id": id.uint32Value, "app": owner,
                "pid": (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? 0,
                "x": Int(1000 * (rect.minX - frame.minX) / frame.width), "y": Int(1000 * (rect.minY - frame.minY) / frame.height),
                "w": Int(1000 * rect.width / frame.width), "h": Int(1000 * rect.height / frame.height),
                "pw": Int(bounds.width), "ph": Int(bounds.height),
            ]
            // WindowServer leaves other apps' titles out without the screen recording grant.
            if let title = window[kCGWindowName as String] as? String, !title.isEmpty { tile["title"] = title }
            result[member.uint64Value, default: []].append(tile)
        }
    }
    return result
}

/// One reading of this Mac, on any thread. Display coordinates are AppKit's: points, y growing
/// upward, origin at the main display (what the board and older peers expect).
/// - verifyWindows: also name the app(s) filling each full-screen Space (from WindowServer), and
///   check whether Mission Control is showing. Actions pass false in their polling loops.
/// - includeWindows: also list the windows on every Space.
func deskRead(verifyWindows: Bool = true, includeWindows: Bool = false) -> [String: Any] {
    let inOverview = verifyWindows && deskOverviewVisible()
    let active = activeDisplays()
    let mainHeight = CGDisplayBounds(CGMainDisplayID()).height
    var screens: [String: [String: Any]] = [:]
    var cgFrames: [String: CGRect] = [:]
    var mainUUID = ""
    for display in active {
        if display.main { mainUUID = display.uuid }
        cgFrames[display.uuid] = display.bounds
        screens[display.uuid] = [
            "id": Int(display.id), "uuid": display.uuid, "name": DisplayNames.shared.name(display.id),
            "x": Int(display.bounds.minX), "y": Int(mainHeight - display.bounds.maxY),
            "w": Int(display.bounds.width), "h": Int(display.bounds.height),
            "builtin": display.builtin, "main": display.main,
        ]
    }
    let groups = PrivateAPI.managedDisplaySpaces() ?? []
    var tiles: [UInt64: [[String: Any]]] = [:]
    if includeWindows {
        var frames: [UInt64: CGRect] = [:]
        for entry in groups {
            var id = entry["Display Identifier"] as? String ?? ""
            if id == "Main" { id = mainUUID }
            guard let frame = cgFrames[id] else { continue }
            for space in entry["Spaces"] as? [[String: Any]] ?? [] {
                if let managed = (space["ManagedSpaceID"] ?? space["id64"]) as? NSNumber { frames[managed.uint64Value] = frame }
            }
        }
        tiles = windowTiles(frames)
    }
    var displays: [[String: Any]] = []
    for entry in groups {
        var id = entry["Display Identifier"] as? String ?? ""
        if id == "Main" { id = mainUUID }
        guard var display = screens[id] else { continue }   // not connected right now
        let current = (entry["Current Space"] as? [String: Any]).flatMap(deskSpaceID)
        display["spaces"] = (entry["Spaces"] as? [[String: Any]] ?? []).compactMap { space -> [String: Any]? in
            guard let uuid = deskSpaceID(space) else { return nil }
            // Older peers and desktop actions use this bit to protect non-user Spaces.
            let special = space["type"] as? Int != 0
            let managed = (space["ManagedSpaceID"] ?? space["id64"]) as? NSNumber ?? 0
            var reading: [String: Any] = ["uuid": uuid, "managedID": managed, "fullscreen": special, "current": uuid == current]
            if special && verifyWindows {
                // "app" names what fills the Space; two names are a Split View.
                let apps = fullscreenApps(space)
                reading["appFullscreen"] = apps.count == 1
                if !apps.isEmpty { reading["app"] = apps.joined(separator: " + ") }
            }
            if includeWindows { reading["windows"] = tiles[managed.uint64Value] ?? [] }
            return reading
        }
        displays.append(display)
    }
    displays.sort { ($0["x"] as? Int ?? 0, $0["y"] as? Int ?? 0) < ($1["x"] as? Int ?? 0, $1["y"] as? Int ?? 0) }
    return ["notchRelay": 1, "overview": inOverview || (verifyWindows && deskOverviewVisible()), "snapshotVersion": 1,
            "desktopActions": 1, "emptyDesktop": 1, "closeAndReturn": 1, "claudeCodeTab": 2,
            "spaceControl": AXIsProcessTrusted(), "machine": deskMachineName(),
            "rev": "caiban-agent-" + AgentVersion.string, "displays": displays]
}

/// The reading as another Mac's menu or agent asks for it over the peer link ("desk").
func deskEncoded() -> String {
    let reading = deskRead()
    guard let data = try? JSONSerialization.data(withJSONObject: reading, options: [.sortedKeys]) else { return "-" }
    let text = data.base64EncodedString()
    return text.count < 8000 ? text : "-"
}

// MARK: - Hub snapshots (all three are views of one reading)

/// The bundles whose windows count as coding sessions.
let sessionBundles = ["codex": "com.openai.codex", "claude": "com.anthropic.claudefordesktop"]

public enum Snapshots {
    /// A reading with windows, for all three snapshot kinds.
    public static func read() -> [String: Any] { deskRead(verifyWindows: true, includeWindows: true) }

    public static func displays(_ reading: [String: Any]) -> [String: Any] {
        let displays = (reading["displays"] as? [[String: Any]] ?? []).map { display -> [String: Any] in
            var copy = display
            copy.removeValue(forKey: "spaces")
            return copy
        }
        return ["machine": reading["machine"] ?? "", "displays": displays]
    }

    public static func spaces(_ reading: [String: Any], windows: Bool = true) -> [String: Any] {
        let displays = (reading["displays"] as? [[String: Any]] ?? []).map { display -> [String: Any] in
            let spaces = (display["spaces"] as? [[String: Any]] ?? []).enumerated().map { index, space -> [String: Any] in
                var row: [String: Any] = [
                    "uuid": space["uuid"] ?? "", "managed_id": space["managedID"] ?? 0, "index": index,
                    "kind": space["fullscreen"] as? Bool == true ? "fullscreen" : "desktop",
                    "current": space["current"] ?? false,
                ]
                if let app = space["appFullscreen"] { row["app_fullscreen"] = app }
                if let name = space["app"] { row["app"] = name }
                if windows, let tiles = space["windows"] { row["windows"] = tiles }
                return row
            }
            return ["display_id": display["id"] ?? 0, "display_uuid": display["uuid"] ?? "", "spaces": spaces]
        }
        return ["machine": reading["machine"] ?? "", "overview": reading["overview"] ?? false,
                "space_control": reading["spaceControl"] ?? false, "displays": displays]
    }

    /// Codex and Claude: is each running, and which of their windows sit on which desktop.
    public static func sessions(_ reading: [String: Any]) -> [String: Any] {
        var pids: [Int32: String] = [:]
        var apps: [[String: Any]] = []
        for (name, bundle) in sessionBundles.sorted(by: { $0.key < $1.key }) {
            let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundle)
            for app in running { pids[app.processIdentifier] = name }
            apps.append(["app": name, "bundle": bundle, "running": !running.isEmpty,
                         "installed": NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) != nil])
        }
        var windows: [[String: Any]] = []
        for display in reading["displays"] as? [[String: Any]] ?? [] {
            for space in display["spaces"] as? [[String: Any]] ?? [] {
                for tile in space["windows"] as? [[String: Any]] ?? [] {
                    guard let pid = tile["pid"] as? Int32, let app = pids[pid],
                          (tile["pw"] as? Int ?? 0) >= 400, (tile["ph"] as? Int ?? 0) >= 320 else { continue }
                    var row: [String: Any] = ["app": app, "window_id": tile["id"] ?? 0,
                                              "display_uuid": display["uuid"] ?? "", "display_id": display["id"] ?? 0,
                                              "space_uuid": space["uuid"] ?? ""]
                    if let title = tile["title"] { row["title"] = title }
                    windows.append(row)
                }
            }
        }
        return ["machine": reading["machine"] ?? "", "apps": apps, "windows": windows]
    }
}
