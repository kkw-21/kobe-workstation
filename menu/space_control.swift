// Switch the selected physical display through the Dock's Mission Control accessibility controls.
import Carbon.HIToolbox
import AppKit
import ApplicationServices
import Carbon.HIToolbox
import ScreenCaptureKit

private func overviewOpen(_ dock: AXUIElement) -> Bool { child(dock, "mc") != nil || !overviewSections(dock).isEmpty }
private func overviewSection(_ dock: AXUIElement, _ screen: CGDirectDisplayID) -> AXUIElement? {
    overviewSections(dock).first { (attribute($0, "AXDisplayID") as? NSNumber)?.uint32Value == screen }
}
// Mission Control is a toggle; the expose.awake notification no longer closes it on macOS 27.
private func closeOverview(_ dock: AXUIElement) {
    guard overviewOpen(dock) else { return }
    if ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27 {
        NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: "/System/Applications/Mission Control.app"), configuration: .init())
    } else {
        DistributedNotificationCenter.default().postNotificationName(Notification.Name("com.apple.expose.awake"), object:nil, userInfo:nil, deliverImmediately:true)
    }
}

private func liveSpaces(_ display: String) -> [[String: Any]] {
    let screens = deskRead(verifyWindows:false)["displays"] as? [[String: Any]] ?? []
    return screens.first { $0["uuid"] as? String == display }?["spaces"] as? [[String: Any]] ?? []
}

// macOS 26.6 Dock-swipe fields, as documented by noswoosh (MIT, see
// licenses/noswoosh.txt). The Dock routes the gesture to the pointer's display.
private func flickSpace(direction: Int, at point: CGPoint) -> Bool {
    func field(_ n: UInt32) -> CGEventField { CGEventField(rawValue:n)! }
    let events = [1, 2, 4].compactMap { phase -> CGEvent? in
        guard let event = CGEvent(source:nil) else { return nil }
        event.location = point
        event.setIntegerValueField(field(55), value:30)   // Dock control event
        event.setIntegerValueField(field(110), value:23)  // Dock swipe
        event.setIntegerValueField(field(123), value:1)   // horizontal
        event.setIntegerValueField(field(132), value:Int64(phase))
        event.setDoubleValueField(field(124), value:0.0001 * Double(direction))
        event.setDoubleValueField(field(129), value:2000 * Double(direction))
        event.setDoubleValueField(field(130), value:2000 * Double(direction))
        return event
    }
    guard events.count == 3 else { return false }
    events.forEach { $0.post(tap:.cgSessionEventTap) }
    return true
}

@_silgen_name("CGSManagedDisplayIsAnimating") private func displayIsAnimating(_ cid:Int32,_ display:CFString) -> Bool

private func quickSelect(_ display: String, _ screen: CGDirectDisplayID, _ space: String) -> Bool {
    let bounds = CGDisplayBounds(screen)
    guard let original = CGEvent(source:nil)?.location else { return false }
    let moved = !bounds.contains(original)
    let point = moved ? CGPoint(x:bounds.midX,y:bounds.midY) : original
    if moved && CGWarpMouseCursorPosition(point) != .success { return false }
    defer {
        if moved, CGEvent(source:nil)?.location == point { CGWarpMouseCursorPosition(original) }
    }
    let spaces = liveSpaces(display)
    guard var index = spaces.firstIndex(where: { $0["current"] as? Bool == true }),
          let destination = spaces.firstIndex(where: { $0["uuid"] as? String == space }) else { return false }
    let step = destination > index ? 1 : -1
    while index != destination {
        let deadline = ProcessInfo.processInfo.systemUptime + 1
        while displayIsAnimating(boardConnection(), display as CFString) {
            if ProcessInfo.processInfo.systemUptime >= deadline { return false }
            Thread.sleep(forTimeInterval:0.012)
        }
        guard let cursor = CGEvent(source:nil)?.location, bounds.contains(cursor),
              flickSpace(direction:step, at:cursor) else { return false }
        index += step
        let expected = spaces[index]["uuid"] as? String
        // WindowServer reports the destination before the Dock finishes the
        // swipe. Keep the gesture on this display until the transition settles.
        let arrivalDeadline = ProcessInfo.processInfo.systemUptime + 1.5
        var stableSince:TimeInterval?
        repeat {
            Thread.sleep(forTimeInterval:0.018)
            let now = ProcessInfo.processInfo.systemUptime
            let current = liveSpaces(display).first { $0["current"] as? Bool == true }
            if current?["uuid"] as? String == expected && !displayIsAnimating(boardConnection(),display as CFString) {
                let start = stableSince ?? now
                if now - start >= 0.18 { break }
                stableSince = start
            } else { stableSince = nil }
            if now >= arrivalDeadline { return false }
        } while true
    }
    return true
}

// A targeted swipe is complete only if the same screen still owns the requested
// Space after the gesture (and its pointer restoration) has finished.
private func selectQuietly(_ display:String, _ screen:CGDirectDisplayID, _ uuid:String) -> Bool {
    guard quickSelect(display,screen,uuid) else { return false }
    return currentSpaceID(on:display,main:CGDisplayIsMain(screen) != 0) == uuid
        && !displayIsAnimating(boardConnection(),display as CFString)
}

private func displayNumber(_ display:String) -> CGDirectDisplayID? {
    NSScreen.screens.compactMap { $0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID }.first { number in
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(number)?.takeRetainedValue() else { return false }
        return CFUUIDCreateString(nil, uuid) as String == display
    }
}

// Ordering a key window on its own Space asks the Dock to switch directly
// to that Space, including when several desktops lie between it and the user.
private final class DesktopFocusWindow: NSWindow {
    override var canBecomeKey: Bool { true }
}
private func focusDesktop(_ display:String, _ screen:CGDirectDisplayID, _ target:[String:Any]) -> Bool {
    guard let managed = target["managedID"] as? NSNumber, managed.uint64Value > 0,
          let uuid = target["uuid"] as? String,
          let frame = NSScreen.screens.first(where:{ ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == screen })?.frame else { return false }
    let window = DesktopFocusWindow(contentRect:NSRect(x:frame.midX,y:frame.midY,width:2,height:2),
                                    styleMask:.borderless,backing:.buffered,defer:false)
    window.isOpaque = false
    window.backgroundColor = .clear
    window.hasShadow = false
    window.ignoresMouseEvents = true
    window.orderBack(nil)
    defer { window.orderOut(nil) }
    let number = NSNumber(value:window.windowNumber)
    moveWindow(number.uint32Value,managed.uint64Value)
    func onTarget() -> Bool {
        (windowSpaces(boardConnection(),7,[number] as CFArray) as? [NSNumber]) == [managed]
    }
    for _ in 0..<20 where !onTarget() { Thread.sleep(forTimeInterval:0.025) }
    guard onTarget() else { return false }
    window.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps:true)
    for _ in 0..<60 {
        if liveSpaces(display).contains(where:{ $0["current"] as? Bool == true && $0["uuid"] as? String == uuid }) { return true }
        RunLoop.current.run(until:Date().addingTimeInterval(0.025))
    }
    return false
}

// macOS 27 no longer accepts the 26.6 synthetic Dock swipe. Use the
// system previous/next desktop shortcut on a single-display workstation.
private func shortcutSelect(_ display:String, _ space:String) -> Bool {
    guard NSScreen.screens.count == 1 else { return false }
    let shortcuts=UserDefaults.standard.persistentDomain(forName:"com.apple.symbolichotkeys")?["AppleSymbolicHotKeys"] as? [String:Any]
    let initial = liveSpaces(display)
    guard let from = initial.firstIndex(where: { $0["current"] as? Bool == true }),
          let to = initial.firstIndex(where: { $0["uuid"] as? String == space }) else { return false }
    let direction = to > from ? 1 : -1
    let hotkey = shortcuts?[direction > 0 ? "81" : "79"] as? [String:Any]
    if hotkey?["enabled"] as? Bool == false { return false }
    if let value = hotkey?["value"] as? [String:Any], let parameters = value["parameters"] as? [Int],
       parameters.count == 3,
       (parameters[1] != (direction > 0 ? 124 : 123) || parameters[2] != 262144) { return false }
    var index = from
    while index != to {
        index += direction
        guard let expected = initial[index]["uuid"] as? String else { return false }
        let waitUntil = ProcessInfo.processInfo.systemUptime + 0.7
        while displayIsAnimating(boardConnection(), display as CFString) {
            if ProcessInfo.processInfo.systemUptime >= waitUntil { return false }
            Thread.sleep(forTimeInterval:0.025)
        }
        let key = Process()
        key.executableURL = URL(fileURLWithPath:"/usr/bin/osascript")
        key.arguments = ["-e", "tell application \"System Events\" to key code "+(direction > 0 ? "124" : "123")+" using control down"]
        key.standardOutput = FileHandle.nullDevice
        key.standardError = FileHandle.nullDevice
        do { try key.run(); key.waitUntilExit() } catch { return false }
        guard key.terminationStatus == 0 else { return false }
        let deadline = ProcessInfo.processInfo.systemUptime + 0.85
        while !liveSpaces(display).contains(where: { $0["uuid"] as? String == expected && $0["current"] as? Bool == true }) {
            if ProcessInfo.processInfo.systemUptime >= deadline { return false }
            Thread.sleep(forTimeInterval:0.025)
        }
    }
    return true
}

// Called on the AppKit thread. Verify both the physical display and the Space identity
// again after Mission Control opens: a Space may move while the animation runs.
func selectDesktop(_ display: String, _ space: String, preferSystemShortcut: Bool = false) -> String {
    let initial = liveSpaces(display)
    guard let target = initial.first(where: { $0["uuid"] as? String == space }) else { return "missing" }
    if target["current"] as? Bool == true { return "ok" }
    guard AXIsProcessTrusted() else {
        if let pane = URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(pane)
        }
        return "accessibility"
    }
    guard let dockApp = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else { return "dock" }
    let dock = AXUIElementCreateApplication(dockApp.processIdentifier)
    let screen = displayNumber(display)
    guard let screen else { return "missing" }
    let opened = !overviewOpen(dock)
    if opened, target["fullscreen"] as? Bool == false, focusDesktop(display,screen,target) { return "ok" }
    let version = ProcessInfo.processInfo.operatingSystemVersion
    if opened && preferSystemShortcut && version.majorVersion == 27, shortcutSelect(display,space) { return "ok" }
    if version.majorVersion == 26 && version.minorVersion >= 6 {
        guard opened else { return "overview" }
        return selectQuietly(display,screen,space) ? "ok" : "unconfirmed"
    }
    if opened {
        let app = Process()
        app.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        app.arguments = ["-a", "/System/Applications/Mission Control.app"]
        do { try app.run(); app.waitUntilExit() } catch { return "dock" }
    }
    Thread.sleep(forTimeInterval: 0.45)
    for _ in 0..<24 {
        Thread.sleep(forTimeInterval: 0.075)
        guard let section = overviewSection(dock, screen),
              let spaces = child(section, "mc.spaces"), let list = child(spaces, "mc.spaces.list") else { continue }
        let items = children(list)
        let reading = liveSpaces(display)
        guard items.count == reading.count, let index = reading.firstIndex(where: { $0["uuid"] as? String == space }) else { continue }
        if AXUIElementPerformAction(items[index], kAXPressAction as CFString) == .success { return "requested" }
    }
    if opened { closeOverview(dock) }
    return "mission-control"
}

private func readPeer() -> [String: Any]? {
    guard let reply = PeerSender.shared.request(type: "desk", body: "-", attempts: 3),
          let data = Data(base64Encoded: reply) else { return nil }
    return (try? JSONSerialization.jsonObject(with:data)) as? [String: Any]
}

func switchFromBoard(_ side: String, _ machine: String, _ display: String, _ space: String, preferSystemShortcut: Bool = false) -> [String: Any] {
    if space == "create" || space == "empty-desktop" || space.contains("/") {
        return boardAction(side, machine, display, space)
    }
    let remote = side == "peer"
    func read() -> [String:Any]? { remote ? readPeer() : deskRead() }
    func target(_ reading: [String:Any]) -> [String:Any]? {
        guard reading["machine"] as? String == machine, let displays = reading["displays"] as? [[String:Any]],
              let spaces = displays.first(where: { $0["uuid"] as? String == display })?["spaces"] as? [[String:Any]] else { return nil }
        return spaces.first { $0["uuid"] as? String == space }
    }
    guard let first = read(), let found = target(first) else { return ["error":"missing"] }
    var status = "ok"
    if found["current"] as? Bool != true {
        if remote {
            guard let access = first["spaceControl"] as? Bool else { return ["error":"upgrade"] }
            // A typed payload on the menu's authenticated status exchange. Unknown
            // menus are excluded by the capability check above.
            guard PeerSender.shared.request(type:"stat", body:"select-space:\(display):\(space)", attempts:3) != nil else { return ["error":"offline"] }
            if !access { return ["error":"accessibility"] }
        } else { status = selectDesktop(display, space, preferSystemShortcut:preferSystemShortcut) }
    }
    guard ["ok","requested"].contains(status) else { return ["error":status] }
    for _ in 0..<24 {
        if var reading = read(), reading["overview"] as? Bool != true, target(reading)?["current"] as? Bool == true {
            reading.removeValue(forKey:"usage")
            reading["local"] = !remote
            if !remote { reading["sampledAt"] = Date().timeIntervalSince1970 }
            return ["reading":reading]
        }
        Thread.sleep(forTimeInterval:0.12)
    }
    return ["error":"unconfirmed"]
}

// Run UI actions in the signed menu app that owns the Accessibility grant.
// The web server's short-lived CLI process only exchanges local request files.
enum BoardSpaceInbox {
    static let folder = URL(fileURLWithPath: installDir).appendingPathComponent("BoardSpaceRequests")
    static let signal = Notification.Name("com.kobe.workstation.board.select-space")
    static func listen() -> NSObjectProtocol {
        DistributedNotificationCenter.default().addObserver(forName: signal, object:nil, queue:.main) { note in
            guard let id = note.object as? String, UUID(uuidString:id) != nil else { return }
            let path = folder.appendingPathComponent(id)
            guard let data = try? Data(contentsOf:path),
                  let request = try? JSONDecoder().decode(Request.self,from:data),
                  request.side == "local", request.machine == deskMachineName(),
                  abs(request.created.timeIntervalSinceNow) < 4 else { return }
            try? FileManager.default.removeItem(at:path)
            let answer = LiveDesktopPlacement.handle(request.display, request.space)
                ?? switchFromBoard(request.side, request.machine, request.display, request.space)
            if let bytes = try? JSONSerialization.data(withJSONObject:answer) {
                try? bytes.write(to:path.appendingPathExtension("reply"),options:.atomic)
            }
        }
    }
    struct Request: Codable {
        let side, machine, display, space: String
        let created: Date
    }
    static func request(_ machine:String,_ display:String,_ space:String) -> [String:Any] {
        let id = UUID().uuidString
        let path = folder.appendingPathComponent(id)
        let reply = path.appendingPathExtension("reply")
        defer {
            try? FileManager.default.removeItem(at:path)
            try? FileManager.default.removeItem(at:reply)
        }
        do {
            try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
            let request = Request(side:"local",machine:machine,display:display,space:space,created:Date())
            try JSONEncoder().encode(request).write(to:path,options:.atomic)
            DistributedNotificationCenter.default().postNotificationName(signal,object:id,userInfo:nil,deliverImmediately:true)
            for _ in 0..<600 {
                if let data = try? Data(contentsOf:reply), let result = try JSONSerialization.jsonObject(with:data) as? [String:Any] { return result }
                Thread.sleep(forTimeInterval:0.05)
            }
        } catch { return ["error":"ipc"] }
        return ["error":"ipc"]
    }
}

// The order on this display is authoritative. Labels and desktop numbers can
// change when macOS removes a Space, so remember the destination's UUID.
private func returnDesktop(_ spaces:[[String:Any]], leaving uuid:String) -> String? {
    let ordinary = spaces.compactMap { row -> String? in
        guard row["fullscreen"] as? Bool == false else { return nil }
        return row["uuid"] as? String
    }
    guard ordinary.count > 1, let index = ordinary.firstIndex(of:uuid) else { return nil }
    return ordinary[index == 0 ? 1 : index - 1]
}

// Remove exactly the requested thumbnail, then confirm the chosen desktop is current.
private func closeDesktop(_ display:String,_ screen:CGDirectDisplayID,_ uuid:String) -> String {
    let initial = liveSpaces(display)
    guard initial.contains(where:{ $0["uuid"] as? String == uuid }) else { return "missing" }
    guard let destination = returnDesktop(initial,leaving:uuid) else { return "protected-space" }
    guard let pid = NSRunningApplication.runningApplications(withBundleIdentifier:"com.apple.dock").first?.processIdentifier else { return "dock" }
    let dock = AXUIElementCreateApplication(pid)
    let opened = !overviewOpen(dock)
    // Leave the desktop before removing it so the Dock need not restore the
    // frontmost app from that desktop while the overview is closing.
    if opened && !initial.contains(where:{ $0["uuid"] as? String == destination && $0["current"] as? Bool == true }) {
        _ = quickSelect(display,screen,destination)
    }
    if opened {
        let task = Process()
        task.executableURL = URL(fileURLWithPath:"/usr/bin/open")
        task.arguments = ["-a","/System/Applications/Mission Control.app"]
        do { try task.run(); task.waitUntilExit() } catch { return "dock" }
    }

    func requestRemoval() -> String {
        for _ in 0..<38 {
            let live = liveSpaces(display)
            guard let index = live.firstIndex(where:{ $0["uuid"] as? String == uuid }) else { return "missing" }
            guard returnDesktop(live,leaving:uuid) != nil else { return "protected-space" }
            if let section = overviewSection(dock,screen), let bar = child(section,"mc.spaces"),
               let list = child(bar,"mc.spaces.list") {
                let tiles = children(list)
                if tiles.count == live.count {
                    let tile = tiles[index]
                    var actions:CFArray?
                    AXUIElementCopyActionNames(tile,&actions)
                    if let remove = (actions as? [String])?.first(where:{ $0.contains("RemoveDesktop") }),
                       liveSpaces(display).compactMap({ $0["uuid"] as? String }) == live.compactMap({ $0["uuid"] as? String }) {
                        let result = AXUIElementPerformAction(tile,remove as CFString)
                        // An IPC timeout can follow a successful press. Read back state; never press twice.
                        return result == .success || result == .cannotComplete ? "requested" : "close-failed"
                    }
                }
            }
            Thread.sleep(forTimeInterval:0.05)
        }
        return "close-failed"
    }

    let result = requestRemoval()
    // The Dock can defer committing removal until it leaves the overview.
    // Escape dismisses an open overview; a second toggle can open it again.
    if opened || result == "requested" {
        // Removing the active Space can temporarily consume Escape during a Dock animation.
        for _ in 0..<3 {
            guard overviewOpen(dock) else { break }
            for pressed in [true,false] {
                let escape = CGEvent(keyboardEventSource:nil,virtualKey:53,keyDown:pressed)
                escape?.flags = []
                escape?.post(tap:.cghidEventTap)
            }
            for _ in 0..<12 {
                Thread.sleep(forTimeInterval:0.04)
                if !overviewOpen(dock) { break }
            }
        }
    }
    guard result == "requested" else { return result }

    func settled(_ check:() -> Bool, within seconds:TimeInterval) -> Bool {
        let end = ProcessInfo.processInfo.systemUptime + seconds
        var since:TimeInterval?
        while ProcessInfo.processInfo.systemUptime < end {
            let now = ProcessInfo.processInfo.systemUptime
            if !overviewOpen(dock), !displayIsAnimating(boardConnection(),display as CFString), check() {
                if now - (since ?? now) >= 0.38 { return true }
                if since == nil { since = now }
            } else { since = nil }
            Thread.sleep(forTimeInterval:0.035)
        }
        return false
    }
    func removed() -> Bool {
        let live = liveSpaces(display)
        return !live.isEmpty && !live.contains { $0["uuid"] as? String == uuid }
    }
    guard settled(removed,within:3) else { return removed() ? "closed-unconfirmed" : "close-failed" }
    let ordinary = liveSpaces(display).filter { $0["fullscreen"] as? Bool == false }
    guard let landing = (ordinary.first(where:{ $0["uuid"] as? String == destination }) ?? ordinary.first)?["uuid"] as? String else { return "closed-unconfirmed" }
    func atDestination() -> Bool { liveSpaces(display).contains { $0["uuid"] as? String == landing && $0["current"] as? Bool == true } }
    for _ in 0..<2 {
        if !atDestination() {
            let status = selectDesktop(display,landing)
            guard ["ok","requested"].contains(status) else { continue }
        }
        if settled(atDestination,within:1.2) { return "selected:" + landing }
    }
    return "closed-unconfirmed"
}

// Use the full window inventory: the windows of an inactive desktop are offscreen.
/// Ordinary app windows that overlap this display, on any desktop.
private func screenWindows(_ screen:CGDirectDisplayID) -> [NSNumber]? {
    guard let windows = CGWindowListCopyWindowInfo([.optionAll,.excludeDesktopElements],0) as? [[String:Any]] else { return nil }
    let bounds = CGDisplayBounds(screen)
    let me = ProcessInfo.processInfo.processIdentifier
    return windows.compactMap { row -> NSNumber? in
        // Our own helper window is placed on the target desktop to select it; it is not someone's work.
        guard row[kCGWindowLayer as String] as? Int == 0, row[kCGWindowOwnerPID as String] as? pid_t != me,
              let rect = row[kCGWindowBounds as String] as? NSDictionary,
              let frame = CGRect(dictionaryRepresentation:rect), frame.width > 1, frame.height > 1, frame.intersects(bounds) else { return nil }
        return row[kCGWindowNumber as String] as? NSNumber
    }
}

/// Window IDs that WindowServer places on one desktop of this display.
private func windowsOnDesktop(_ managed:NSNumber, screen:CGDirectDisplayID) -> Set<NSNumber>? {
    guard let ids = screenWindows(screen) else { return nil }
    var result = Set<NSNumber>()
    for id in ids where (windowSpaces(boardConnection(),7,[id] as CFArray) as? [NSNumber])?.contains(managed) == true { result.insert(id) }
    return result
}

/// Names of regular apps owning any of these windows when the window lives on this desktop alone.
/// Overlays, menu-bar panels and helpers (accessory or background apps) are not someone's work.
private func newAppWindowOwners(_ ids:Set<NSNumber>, only managed:NSNumber) -> [String] {
    guard !ids.isEmpty, let rows = CGWindowListCopyWindowInfo([.optionAll,.excludeDesktopElements],0) as? [[String:Any]] else { return [] }
    var names = Set<String>()
    for row in rows {
        guard let id = row[kCGWindowNumber as String] as? NSNumber, ids.contains(id),
              (row[kCGWindowAlpha as String] as? Double ?? 1) > 0,
              (windowSpaces(boardConnection(),7,[id] as CFArray) as? [NSNumber]) == [managed],
              let pid = row[kCGWindowOwnerPID as String] as? pid_t,
              NSRunningApplication(processIdentifier:pid)?.activationPolicy == .regular else { continue }
        names.insert(row[kCGWindowOwnerName as String] as? String ?? "?")
    }
    return names.sorted()
}

private func occupiedDesktops(on screen:CGDirectDisplayID) -> Set<NSNumber>? {
    guard let ids = screenWindows(screen) else { return nil }
    if ids.isEmpty { return [] }
    guard let spaces = windowSpaces(boardConnection(),7,ids as CFArray) as? [NSNumber] else { return nil }
    return Set(spaces)
}

private func createDesktop(_ display:String, _ screen:CGDirectDisplayID) -> String {
    let before = Set(liveSpaces(display).compactMap { $0["uuid"] as? String })
    guard !before.isEmpty, let pid = NSRunningApplication.runningApplications(withBundleIdentifier:"com.apple.dock").first?.processIdentifier else { return "missing" }
    let dock = AXUIElementCreateApplication(pid)
    let opened = !overviewOpen(dock)
    if opened {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath:"/usr/bin/open")
        proc.arguments = ["-a","Mission Control"]
        do { try proc.run(); proc.waitUntilExit() } catch { return "dock" }
    }
    defer { if opened { closeOverview(dock) } }
    for _ in 0..<30 {
        Thread.sleep(forTimeInterval:0.07)
        guard let section = overviewSection(dock,screen),
              let spaces = child(section,"mc.spaces"), let add = child(spaces,"mc.spaces.add") else { continue }
        guard AXUIElementPerformAction(add,kAXPressAction as CFString) == .success else { return "create-failed" }
        for _ in 0..<40 {
            Thread.sleep(forTimeInterval:0.06)
            let added = liveSpaces(display).compactMap { $0["uuid"] as? String }.filter { !before.contains($0) }
            if added.count == 1 { return "created:" + added[0] }
        }
        return "unconfirmed"
    }
    return "create-failed"
}

@_silgen_name("boardMoveWindow") private func moveWindow(_ window:UInt32,_ space:UInt64)
@_silgen_name("CGSCopySpacesForWindows") private func windowSpaces(_ connection:Int32,_ mask:Int32,_ windows:CFArray) -> CFArray
@_silgen_name("CGSMainConnectionID") private func boardConnection() -> Int32

private func openEmptyDesktop(_ display:String,_ screen:CGDirectDisplayID) -> String {
    guard let occupied = occupiedDesktops(on: screen) else { return "desktop-inventory" }
    let spaces = liveSpaces(display)
    guard let current = spaces.firstIndex(where:{ $0["current"] as? Bool == true }) else { return "missing" }
    let empty = spaces.indices.filter { index in
        guard spaces[index]["fullscreen"] as? Bool == false, let id = spaces[index]["managedID"] as? NSNumber,
              id.uint64Value > 0 else { return false }
        return !occupied.contains(id)
    }
    // A repeated request must keep the same destination when already empty.
    guard let index = empty.min(by:{ abs($0-current) < abs($1-current) }), let uuid = spaces[index]["uuid"] as? String else { return "no-empty-desktop" }
    if index != current {
        guard AXIsProcessTrusted() else { return "accessibility" }
        let known = Set(screenWindows(screen) ?? [])
        // A Dock swipe only reaches the display under the physical pointer, which a request from the paired Mac
        // cannot count on. Use the same pointer-independent selection as the desktop and chat buttons.
        let status = selectDesktop(display,uuid)
        guard ["ok","requested"].contains(status) else { return status == "unconfirmed" ? "empty-unconfirmed" : status }
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        while !liveSpaces(display).contains(where:{ $0["uuid"] as? String == uuid && $0["current"] as? Bool == true }) {
            if ProcessInfo.processInfo.systemUptime >= deadline { return "empty-unconfirmed" }
            RunLoop.current.run(until:Date().addingTimeInterval(0.04))
        }
        // Windows shown on every desktop (menu-bar panels, overlays) report membership in whichever desktop is
        // current, so they appear on the target as soon as we arrive. Only a window that did not exist before the
        // switch means someone opened something there.
        guard let id = spaces[index]["managedID"] as? NSNumber,
              let arrived = windowsOnDesktop(id, screen:screen) else { return "desktop-inventory" }
        let owners = newAppWindowOwners(arrived.subtracting(known), only:id)
        if !owners.isEmpty { return "desktop-became-busy:" + owners.joined(separator:",") }
    }
    return "selected:" + uuid
}


// New standalone chat is the Codex-specific command in the unified app.
private func startCodexSession(_ window: AXUIElement, _ app: AXUIElement, _ running: NSRunningApplication) -> Bool {
    func focused() -> Bool {
        guard running.isActive, let focused = attribute(app,"AXFocusedWindow") else { return false }
        return CFEqual(focused,window)
    }
    AXUIElementSetAttributeValue(window,kAXMainAttribute as CFString,kCFBooleanTrue)
    AXUIElementSetAttributeValue(app,kAXFocusedWindowAttribute as CFString,window)
    for _ in 0..<12 where !focused() { Thread.sleep(forTimeInterval:0.05) }
    guard focused(), let code = standaloneChatKey(), let down = CGEvent(keyboardEventSource:nil,virtualKey:code,keyDown:true),
          let up = CGEvent(keyboardEventSource:nil,virtualKey:code,keyDown:false) else { return false }
    down.flags = [.maskCommand,.maskAlternate]
    up.flags = down.flags
    guard focused() else { return false }
    down.postToPid(running.processIdentifier)
    up.postToPid(running.processIdentifier)
    return true
}

private func standaloneChatKey() -> CGKeyCode? {
    let sources = [TISCopyCurrentKeyboardLayoutInputSource(), TISCopyCurrentASCIICapableKeyboardLayoutInputSource()]
    for source in sources.compactMap({ $0?.takeRetainedValue() }) {
        guard let raw = TISGetInputSourceProperty(source,kTISPropertyUnicodeKeyLayoutData) else { continue }
        let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue()
        guard let bytes = CFDataGetBytePtr(data) else { continue }
        let layout = UnsafeRawPointer(bytes).assumingMemoryBound(to:UCKeyboardLayout.self)
        for code in UInt16(0)..<128 {
            var dead:UInt32 = 0, count = 0, character:UniChar = 0
            if UCKeyTranslate(layout,code,UInt16(kUCKeyActionDisplay),0,UInt32(LMGetKbdType()),OptionBits(kUCKeyTranslateNoDeadKeysMask),&dead,1,&count,&character) == noErr,
               count == 1, character == 111 || character == 79 { return code }
        }
    }
    return nil
}


@_silgen_name("boardOpenClaudeDraft")
private func openClaudeDraft(_ pid:pid_t, _ space:UInt64, _ display:CGDirectDisplayID,
                             _ item:AXUIElement, _ accessibleWindows:CFArray, _ draftTitles:CFArray) -> Int64

private func openClaudeCode(_ display:String, _ screen:CGDirectDisplayID, _ space:String) -> String {
    let bundle = "com.anthropic.claudefordesktop"
    guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier:bundle) else { return "not-installed" }
    guard let target = liveSpaces(display).first(where:{ $0["uuid"] as? String == space }),
          let managed = target["managedID"] as? NSNumber, managed.uint64Value > 0 else { return "missing" }
    guard target["fullscreen"] as? Bool == false else { return "fullscreen" }
    func current() -> Bool { liveSpaces(display).contains { $0["current"] as? Bool == true && $0["uuid"] as? String == space } }
    func wait(_ seconds:TimeInterval, _ check:() -> Bool) -> Bool {
        let end = ProcessInfo.processInfo.systemUptime + seconds
        while !check() {
            if ProcessInfo.processInfo.systemUptime >= end { return false }
            RunLoop.current.run(until:Date().addingTimeInterval(0.04))
        }
        return true
    }
    let selected = selectDesktop(display,space)
    guard ["ok","requested"].contains(selected) else { return selected }
    guard wait(2,current) else { return "unconfirmed" }

    let bounds = CGDisplayBounds(screen)
    func belongs(_ id:CGWindowID) -> Bool {
        (windowSpaces(boardConnection(),7,[NSNumber(value:id)] as CFArray) as? [NSNumber]) == [managed]
    }
    func running() -> NSRunningApplication? { NSRunningApplication.runningApplications(withBundleIdentifier:bundle).first }
    if running() == nil {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        NSWorkspace.shared.openApplication(at:url,configuration:config)
    }
    guard wait(5,{ running()?.isFinishedLaunching == true }), let proc = running() else { return "app-command" }
    let app = AXUIElementCreateApplication(proc.processIdentifier)
    AXUIElementSetMessagingTimeout(app,1)
    func menu(_ titles:[String]) -> AXUIElement? {
        guard let bar = attribute(app,"AXMenuBar") else { return nil }
        return children(unsafeDowncast(bar,to:AXUIElement.self)).flatMap(children).flatMap(children).first {
            titles.contains(attribute($0,"AXTitle") as? String ?? "") && attribute($0,"AXEnabled") as? Bool == true
        }
    }
    let newWindow = ["New Session in New Window","在新窗口中新建会话","在新窗口中创建新会话","在新視窗中新增工作階段"]
    let newTab = ["New Session","新建会话","新会话","新增工作階段"]
    let code = ["Code","代码","程式碼"]
    func windows() -> [AXUIElement] {
        (attribute(app,"AXWindows") as? [AXUIElement] ?? []).filter { attribute($0,"AXSubrole") as? String == "AXStandardWindow" }
    }
    func onTarget(_ window:AXUIElement) -> Bool {
        // Electron's cached AXPosition can still describe the old monitor.
        // The compositor owns both the actual displayed frame and Space membership.
        guard let id = windowID(window), belongs(id),
              let info = (CGWindowListCopyWindowInfo(.optionIncludingWindow,id) as? [[String:Any]])?.first,
              info[kCGWindowIsOnscreen as String] as? Bool == true,
              let raw = info[kCGWindowBounds as String] as? NSDictionary,
              let frame = CGRect(dictionaryRepresentation:raw) else { return false }
        return bounds.contains(CGPoint(x:frame.midX,y:frame.midY))
    }
    func focused(_ id:CGWindowID) -> Bool {
        guard let win = attribute(app,"AXFocusedWindow") else { return false }
        return windowID(unsafeDowncast(win,to:AXUIElement.self)) == id
    }
    // A popped-out session cannot host tabs. Claude's File > New Session
    // always targets the main workspace, which has the Chat/Code mode picker.
    func isWorkspace(_ window:AXUIElement) -> Bool {
        var queue = [window], index = 0
        while index < queue.count && index < 400 {
            let element = queue[index]
            index += 1
            if attribute(element,"AXRole") as? String == "AXRadioButton",
               code.contains(attribute(element,"AXTitle") as? String ?? "") { return true }
            queue.append(contentsOf:children(element))
        }
        return false
    }
    guard wait(5,{ menu(newWindow) != nil || menu(code) != nil }) else { return "claude-code-command" }
    if menu(newWindow) == nil {
        guard let item = menu(code), AXUIElementPerformAction(item,kAXPressAction as CFString) == .success,
              wait(3,{ menu(newWindow) != nil }) else { return "claude-code-command" }
    }
    if !current() {
        let status = selectDesktop(display,space)
        guard ["ok","requested"].contains(status), wait(2,current) else { return "unconfirmed" }
    }
    if let window = windows().first(where:{ onTarget($0) && isWorkspace($0) }), let id = windowID(window) {
        proc.activate(options:[])
        AXUIElementPerformAction(window,kAXRaiseAction as CFString)
        AXUIElementSetAttributeValue(window,kAXMainAttribute as CFString,kCFBooleanTrue)
        AXUIElementSetAttributeValue(app,kAXFocusedWindowAttribute as CFString,window)
        guard wait(1,{ current() && focused(id) && onTarget(window) }),
              let item = menu(newTab), AXUIElementPerformAction(item,kAXPressAction as CFString) == .success else { return "claude-code-command" }
        return current() && focused(id) ? "ok" : "placement"
    }
    guard let item = menu(newWindow), current() else { return "claude-code-command" }
    let existing = (attribute(app,"AXWindows") as? [AXUIElement] ?? []).compactMap(windowID)
    let result = openClaudeDraft(proc.processIdentifier,managed.uint64Value,screen,item,existing as CFArray,
                                newTab.map { $0.lowercased() } as CFArray)
    if result == -1 { return "unsupported" }
    if result == -2 { return "claude-code-command" }
    if result == -3 { return "recording" }
    guard result > 0, let id = CGWindowID(exactly:result), current(),
          wait(1,{ windows().contains { windowID($0) == id && onTarget($0) } }),
          let window = windows().first(where:{ windowID($0) == id }) else { return "placement" }
    proc.activate(options:[])
    AXUIElementPerformAction(window,kAXRaiseAction as CFString)
    return wait(0.7,{ focused(id) && current() && onTarget(window) }) ? "ok" : "placement"
}

@_silgen_name("boardMoveWindow") private func boardMoveCodexWindow(_ window:UInt32,_ space:UInt64)
private func openDesktopApp(_ kind:String,_ display:String,_ screen:CGDirectDisplayID,_ space:String) -> String {
    guard let target = liveSpaces(display).first(where: { $0["uuid"] as? String == space }) else { return "missing" }
    guard target["fullscreen"] as? Bool != true else { return "fullscreen" }
    let bundles = ["codex":"com.openai.codex","youtube":"com.google.Chrome"]
    guard let bundle = bundles[kind] else { return "invalid" }
    guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier:bundle) else { return "not-installed" }
    func current() -> Bool { liveSpaces(display).contains { $0["current"] as? Bool == true && $0["uuid"] as? String == space } }
    if NSRunningApplication.runningApplications(withBundleIdentifier:bundle).isEmpty {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        NSWorkspace.shared.openApplication(at:url,configuration:config)
    }
    for _ in 0..<60 {
        Thread.sleep(forTimeInterval:0.1)
        guard let pid = NSRunningApplication.runningApplications(withBundleIdentifier:bundle).first?.processIdentifier else { continue }
        let app = AXUIElementCreateApplication(pid)
        guard let menuBar = attribute(app,"AXMenuBar") else { continue }
        let menus = children(unsafeDowncast(menuBar,to:AXUIElement.self))
        func menuItem(_ titles:[String]) -> AXUIElement? {
            menus.flatMap({ children($0) }).flatMap({ children($0) }).first { titles.contains(attribute($0,"AXTitle") as? String ?? "") }
        }
        let item = menuItem(["New Window","新建窗口","新窗口"])
        if kind != "youtube" && item == nil { continue }
        func windows() -> [AXUIElement] { attribute(app,"AXWindows") as? [AXUIElement] ?? [] }
        // Include off-Space windows even if AX does not currently enumerate them.
        let existing = (CGWindowListCopyWindowInfo(.optionAll,kCGNullWindowID) as? [[String:Any]] ?? []).filter { ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid }
        let before = Set(existing.compactMap { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value })
        let existingAX = Set(windows().compactMap(windowID))
        if kind == "youtube" {
            guard let executable = Bundle(url:url)?.executableURL else { return "not-installed" }
            let launcher = Process()
            launcher.executableURL = executable
            launcher.arguments = ["--new-window","https://www.youtube.com/"]
            launcher.standardOutput = FileHandle.nullDevice
            launcher.standardError = FileHandle.nullDevice
            do { try launcher.run() } catch { return "app-command" }
        } else if let item, AXUIElementPerformAction(item,kAXPressAction as CFString) != .success { return "app-command" }
        for _ in 0..<60 {
            Thread.sleep(forTimeInterval:0.08)
            let candidate = windows().first(where:{ attribute($0,"AXSubrole") as? String == "AXStandardWindow" && windowID($0).map { !before.contains($0) && !existingAX.contains($0) } == true })
            guard let window = candidate, let id = windowID(window) else { continue }
            let bounds = CGDisplayBounds(screen)
            var pos = CGPoint(x:bounds.minX+28,y:bounds.minY+48)
            if let value = AXValueCreate(.cgPoint,&pos) { AXUIElementSetAttributeValue(window,kAXPositionAttribute as CFString,value) }
            Thread.sleep(forTimeInterval:0.15)
            guard let managed = target["managedID"] as? NSNumber, managed.uint64Value > 0 else { return "missing" }
            func placed() -> Bool {
                (windowSpaces(boardConnection(),7,[NSNumber(value:id)] as CFArray) as? [NSNumber] ?? []).contains(managed)
            }
            if kind == "codex", !placed() { boardMoveCodexWindow(id,managed.uint64Value) }
            for _ in 0..<16 where !placed() { Thread.sleep(forTimeInterval:0.05) }
            guard placed() else { return "placement" }
            if !current() { _ = selectDesktop(display,space) }
            for _ in 0..<20 where !current() { Thread.sleep(forTimeInterval:0.05) }
            func visibleOnScreen() -> Bool {
                guard let info = (CGWindowListCopyWindowInfo([.optionOnScreenOnly,.excludeDesktopElements],0) as? [[String:Any]])?.first(where:{ ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == id }),
                      let rect = info[kCGWindowBounds as String] as? NSDictionary, let frame = CGRect(dictionaryRepresentation:rect) else { return false }
                return bounds.contains(CGPoint(x:frame.minX+20,y:frame.minY+20))
            }
            for _ in 0..<16 where !visibleOnScreen() { Thread.sleep(forTimeInterval:0.05) }
            guard current(), visibleOnScreen() else { return "placement" }
            NSRunningApplication(processIdentifier:pid)?.activate(options:[])
            AXUIElementPerformAction(window,kAXRaiseAction as CFString)
            if kind == "codex" {
                guard let running = NSRunningApplication(processIdentifier:pid),
                      startCodexSession(window,app,running) else { return "app-command" }
                // App commands are asynchronous. Confirm focus and placement
                // after the new editor has had a chance to take focus.
                Thread.sleep(forTimeInterval:0.20)
                guard let focus = attribute(app,"AXFocusedWindow"),
                      windowID(unsafeDowncast(focus,to:AXUIElement.self)) == id,
                      placed(), current(), visibleOnScreen() else { return "placement" }
            }
            return "ok"
        }
        return "app-window"
    }
    return "app-command"
}

@available(macOS 14.0, *)
private func desktopSnapshot(_ display:String,_ screen:CGDirectDisplayID,_ space:String,_ requestAccess:Bool) -> String {
    func matches() -> Bool { liveSpaces(display).contains { $0["uuid"] as? String == space && $0["current"] as? Bool == true } }
    guard !deskOverviewVisible() else { return "overview" }
    guard matches() else { return "inactive" }
    guard CGPreflightScreenCaptureAccess() || (requestAccess && CGRequestScreenCaptureAccess()) else { return "recording" }
    let done = DispatchSemaphore(value:0)
    var result = "capture"
    SCShareableContent.getExcludingDesktopWindows(false,onScreenWindowsOnly:true) { content,_ in
        guard let selected = content?.displays.first(where:{ $0.displayID == screen }) else { done.signal(); return }
        let config = SCStreamConfiguration()
        config.width = 256
        config.height = max(1, Int(Double(selected.height) * 256 / Double(max(1,selected.width))))
        config.showsCursor = false
        SCScreenshotManager.captureImage(contentFilter:SCContentFilter(display:selected,excludingWindows:[]),configuration:config) { image,_ in
            defer { done.signal() }
            guard let image else { return }
            // Leave room for base64 and the authenticated reply inside macOS's
            // UDP datagram limit, including when a busy desktop compresses poorly.
            for width in [256,192,128,96] {
                let height = max(1,image.height * width / max(1,image.width))
                guard let canvas = CGContext(data:nil,width:width,height:height,bitsPerComponent:8,
                    bytesPerRow:0,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue) else { continue }
                canvas.interpolationQuality = .high
                canvas.draw(image,in:CGRect(x:0,y:0,width:width,height:height))
                guard let scaled = canvas.makeImage() else { continue }
                let bitmap = NSBitmapImageRep(cgImage:scaled)
                for quality in [0.65,0.4,0.2] {
                    if let jpeg = bitmap.representation(using:.jpeg,properties:[.compressionFactor:quality]), jpeg.count <= 5900 {
                        result = "jpeg:" + jpeg.base64EncodedString()
                        return
                    }
                }
            }
        }
    }
    guard done.wait(timeout:.now()+3) == .success else { return "capture" }
    guard !deskOverviewVisible() else { return "overview" }
    return matches() ? result : "inactive"
}

private func runDesktopAction(_ display:String,_ action:String) -> String {
    guard let screen = displayNumber(display) else { return "missing" }
    let preview = action.split(separator:"/").map(String.init)
    if preview.count == 2, ["snapshot","snapshot-request"].contains(preview[0]) {
        if #available(macOS 14.0, *) { return desktopSnapshot(display,screen,preview[1],preview[0] == "snapshot-request") }
        return "unsupported"
    }
    if action == "create" {
        guard AXIsProcessTrusted() else { return "accessibility" }
        return createDesktop(display,screen)
    }
    if action == "empty-desktop" { return openEmptyDesktop(display,screen) }
    guard AXIsProcessTrusted() else { return "accessibility" }
    let parts = action.split(separator:"/").map(String.init)
    if parts.count == 2, ["close","close-and-return"].contains(parts[0]) { return closeDesktop(display,screen,parts[1]) }
    if parts.count == 2, ["claude","claude-code-tab"].contains(parts[0]) { return openClaudeCode(display,screen,parts[1]) }
    guard parts.count == 2, ["codex","youtube"].contains(parts[0]) else { return "invalid" }
    return openDesktopApp(parts[0],display,screen,parts[1])
}

// The authenticated peer listener replies immediately. The sender polls the
// same operation ID; retransmitted packets never create a second desktop.
private let actionLock = NSLock()
nonisolated(unsafe) private var lastAction = (id:"",status:"")
func handlePeerDesktopAction(_ body:String) -> String {
    let parts = body.split(separator:":").map(String.init)
    guard let id = parts.first, UUID(uuidString:id) != nil else { return "invalid" }
    actionLock.lock()
    defer { actionLock.unlock() }
    if lastAction.id == id {
        let status = lastAction.status
        guard status.hasPrefix("jpeg:") else { return status }
        let payload = status.dropFirst(5)
        let chunkSize = 896
        if parts.count == 1 { return "chunks:" + String((payload.count + chunkSize - 1) / chunkSize) }
        guard parts.count == 3, parts[1] == "part", let index = Int(parts[2]),
              index >= 0, index < (payload.count + chunkSize - 1) / chunkSize else { return "invalid" }
        return String(payload.dropFirst(index * chunkSize).prefix(chunkSize))
    }
    guard parts.count == 3, UUID(uuidString:parts[1]) != nil else { return "missing" }
    if lastAction.status == "running" { return "busy" }
    lastAction = (id,"running")
    DispatchQueue.main.async {
        let result = runDesktopAction(parts[1],parts[2])
        actionLock.lock(); lastAction = (id,result); actionLock.unlock()
    }
    return "running"
}

private func boardAction(_ side:String,_ machine:String,_ display:String,_ action:String) -> [String:Any] {
    let local = side == "local"
    var status:String
    if local {
        guard machine == deskMachineName() else { return ["error":"missing"] }
        status = runDesktopAction(display,action)
    } else {
        guard let first = readPeer(), first["machine"] as? String == machine else { return ["error":"offline"] }
        if ["create","empty-desktop"].contains(action), first["emptyDesktop"] as? Int != 1 { return ["error":"upgrade"] }
        if action.hasPrefix("close-and-return/"), first["closeAndReturn"] as? Int != 1 { return ["error":"upgrade"] }
        if action.hasPrefix("claude"), (first["claudeCodeTab"] as? Int ?? 0) < 2 { return ["error":"upgrade"] }
        if action.hasPrefix("snapshot"), first["snapshotVersion"] as? Int != 1 { return ["error":"upgrade"] }
        guard first["desktopActions"] as? Int == 1 else { return ["error":"upgrade"] }
        let id = UUID().uuidString
        guard let reply = PeerSender.shared.request(type:"desktop-action",body:"\(id):\(display):\(action)",attempts:3) else { return ["error":"offline"] }
        status = reply
        for _ in 0..<110 {
            if status != "running" { break }
            Thread.sleep(forTimeInterval:0.16)
            if let reply = PeerSender.shared.request(type:"desktop-action",body:id) { status = reply }
        }
        if action.hasPrefix("snapshot"), status.hasPrefix("chunks:"),
           let count = Int(status.dropFirst(7)), (1...16).contains(count) {
            var payload = ""
            for index in 0..<count {
                guard let chunk = PeerSender.shared.request(type:"desktop-action",body:"\(id):part:\(index)",attempts:3),
                      !chunk.isEmpty, chunk.count <= 896 else { return ["error":"offline"] }
                payload += chunk
            }
            status = "jpeg:" + payload
        }
    }
    if action.hasPrefix("snapshot"), status.hasPrefix("jpeg:") { return ["jpeg":String(status.dropFirst(5))] }
    let closing = action.hasPrefix("close/") || action.hasPrefix("close-and-return/")
    let closed = closing ? action.split(separator:"/").last.map(String.init) : nil
    let partial = closing && status == "closed-unconfirmed"
    let created = status.hasPrefix("created:") ? String(status.dropFirst("created:".count)) : nil
    guard status == "ok" || created != nil || status.hasPrefix("selected:") || partial else { return ["error":status] }
    let selected = status.hasPrefix("selected:") ? String(status.dropFirst("selected:".count)) : nil
    let deadline = ProcessInfo.processInfo.systemUptime + 2.5
    repeat {
        var settling = false
        if var reading = local ? deskRead() : readPeer() {
            // A layout read while Mission Control is still closing is not a confirmation yet.
            settling = reading["overview"] as? Bool == true
            let displays = reading["displays"] as? [[String:Any]] ?? []
            if !settling, let spaces = displays.first(where:{ $0["uuid"] as? String == display })?["spaces"] as? [[String:Any]], !spaces.isEmpty,
               created.map({ id in spaces.contains { $0["uuid"] as? String == id } }) ?? true,
               closed.map({ id in !spaces.contains { $0["uuid"] as? String == id } }) ?? true,
               selected.map({ id in spaces.contains { $0["uuid"] as? String == id && $0["current"] as? Bool == true } }) ?? true {
                reading.removeValue(forKey:"usage")
                reading["local"] = local
                if local { reading["sampledAt"] = Date().timeIntervalSince1970 }
                var answer:[String:Any] = ["reading":reading]
                if let created { answer["created"] = created }
                if let selected { answer["selected"] = selected }
                return answer
            }
        }
        if local && !settling { break }
        // The receiver's periodic desk report can lag its completed UI action.
        Thread.sleep(forTimeInterval:0.12)
    } while ProcessInfo.processInfo.systemUptime < deadline
    return ["error":closing ? "closed-unconfirmed" : "unconfirmed"]
}
