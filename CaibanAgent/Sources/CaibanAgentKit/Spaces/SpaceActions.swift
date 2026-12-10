// Space actions: switch, create and close Mission Control desktops through the Dock's accessibility
// controls. Moved from menu/space_control.swift. There it ran on the menu's main thread; here every
// entry point runs on the agent's one action queue (ActionRunner), pauses go through actionPause so a
// command past its deadline unwinds, helper tools have a bounded wait, and only the AppKit steps of
// focusDesktop hop to the main thread.
import AppKit
import ApplicationServices
import ScreenCaptureKit

/// The menus' channel to the other Mac (peer link channel 2), set by the agent when a peer is configured.
enum SpacePeer {
    nonisolated(unsafe) static var sender: PeerSender?
}

func overviewOpen(_ dock: AXUIElement) -> Bool { child(dock, "mc") != nil || !overviewSections(dock).isEmpty }
func overviewSection(_ dock: AXUIElement, _ screen: CGDirectDisplayID) -> AXUIElement? {
    overviewSections(dock).first { (attribute($0, "AXDisplayID") as? NSNumber)?.uint32Value == screen }
}
// Mission Control is a toggle; the expose.awake notification no longer closes it on macOS 27.
func closeOverview(_ dock: AXUIElement) {
    guard overviewOpen(dock) else { return }
    if ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27 {
        NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: "/System/Applications/Mission Control.app"), configuration: .init())
    } else {
        DistributedNotificationCenter.default().postNotificationName(Notification.Name("com.apple.expose.awake"), object:nil, userInfo:nil, deliverImmediately:true)
    }
}

func liveSpaces(_ display: String) -> [[String: Any]] {
    let screens = deskRead(verifyWindows:false)["displays"] as? [[String: Any]] ?? []
    return screens.first { $0["uuid"] as? String == display }?["spaces"] as? [[String: Any]] ?? []
}

// macOS 26.6 Dock-swipe fields, as documented by noswoosh (MIT, see
// licenses/noswoosh.txt). The Dock routes the gesture to the pointer's display.
func flickSpace(direction: Int, at point: CGPoint) -> Bool {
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

func displayIsAnimating(_ cid:Int32,_ display:CFString) -> Bool { PrivateAPI.displayIsAnimating(display as String) }

func quickSelect(_ display: String, _ screen: CGDirectDisplayID, _ space: String) -> Bool {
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
            actionPause(0.012)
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
            actionPause(0.018)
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

// Ordering a key window on its own Space asks the Dock to switch directly
// to that Space, including when several desktops lie between it and the user.
final class DesktopFocusWindow: NSWindow {
    override var canBecomeKey: Bool { true }
}
func focusDesktop(_ display:String, _ screen:CGDirectDisplayID, _ target:[String:Any]) -> Bool {
    guard let managed = target["managedID"] as? NSNumber, managed.uint64Value > 0,
          let uuid = target["uuid"] as? String,
          let bounds = activeDisplays().first(where:{ $0.id == screen })?.bounds else { return false }
    // AppKit's frame of that display: y grows upward from the main display's bottom edge.
    let mainHeight = CGDisplayBounds(CGMainDisplayID()).height
    let frame = NSRect(x:bounds.minX,y:mainHeight-bounds.maxY,width:bounds.width,height:bounds.height)
    // The window itself is AppKit's and lives on the main thread; the waiting does not.
    let window:DesktopFocusWindow = onMain {
        let window = DesktopFocusWindow(contentRect:NSRect(x:frame.midX,y:frame.midY,width:2,height:2),
                                        styleMask:.borderless,backing:.buffered,defer:false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        window.orderBack(nil)
        return window
    }
    defer { onMain { window.orderOut(nil) } }
    let number = NSNumber(value:onMain { window.windowNumber })
    moveWindow(number.uint32Value,managed.uint64Value)
    func onTarget() -> Bool {
        (windowSpaces(boardConnection(),7,[number] as CFArray) as? [NSNumber]) == [managed]
    }
    for _ in 0..<20 where !onTarget() { actionPause(0.025) }
    guard onTarget() else { return false }
    onMain {
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps:true)
    }
    for _ in 0..<60 {
        if liveSpaces(display).contains(where:{ $0["current"] as? Bool == true && $0["uuid"] as? String == uuid }) { return true }
        actionPause(0.025)
    }
    return false
}

// Called on the AppKit thread. Verify both the physical display and the Space identity
// again after Mission Control opens: a Space may move while the animation runs.
func shortcutSelect(_ display:String, _ space:String) -> Bool {
    guard activeDisplays().count == 1 else { return false }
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
            actionPause(0.025)
        }
        guard runTool("/usr/bin/osascript",["-e", "tell application \"System Events\" to key code "+(direction > 0 ? "124" : "123")+" using control down"],timeout:3) == 0 else { return false }
        let deadline = ProcessInfo.processInfo.systemUptime + 0.85
        while !liveSpaces(display).contains(where: { $0["uuid"] as? String == expected && $0["current"] as? Bool == true }) {
            if ProcessInfo.processInfo.systemUptime >= deadline { return false }
            actionPause(0.025)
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
    AXUIElementSetMessagingTimeout(dock, 1.5)   // a stuck Dock must not hold the action queue
    let screen = displayNumber(display)
    guard let screen else { return "missing" }
    let opened = !overviewOpen(dock)
    if opened && preferSystemShortcut && ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 27, shortcutSelect(display,space) { return "ok" }
    let version = ProcessInfo.processInfo.operatingSystemVersion
    if opened && version.majorVersion == 26 && version.minorVersion >= 6,
       quickSelect(display, screen, space) { return "requested" }
    if opened && !preferSystemShortcut, target["fullscreen"] as? Bool == false, focusDesktop(display,screen,target) { return "ok" }
    if opened {
        guard runTool("/usr/bin/open",["-a", "/System/Applications/Mission Control.app"]) != nil else { return "dock" }
    }
    actionPause( 0.45)
    for _ in 0..<24 {
        actionPause( 0.075)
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

func readPeer() -> [String: Any]? {
    guard let reply = SpacePeer.sender?.request(type: "desk", body: "-", attempts: 3),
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
            guard SpacePeer.sender?.request(type:"stat", body:"select-space:\(display):\(space)", attempts:3) != nil else { return ["error":"offline"] }
            if !access { return ["error":"accessibility"] }
        } else { status = selectDesktop(display, space, preferSystemShortcut:preferSystemShortcut) }
    }
    guard ["ok","requested"].contains(status) else { return ["error":status] }
    for _ in 0..<24 {
        if var reading = read(), reading["overview"] as? Bool != true, target(reading)?["current"] as? Bool == true {
            reading.removeValue(forKey:"usage")
            reading["local"] = !remote
            return ["reading":reading]
        }
        actionPause(0.12)
    }
    return ["error":"unconfirmed"]
}

// The Mission Control thumbnail exposes AXRemoveDesktop for ordinary Spaces.
func closeDesktop(_ display:String,_ screen:CGDirectDisplayID,_ uuid:String) -> String {
    guard let pid = NSRunningApplication.runningApplications(withBundleIdentifier:"com.apple.dock").first?.processIdentifier else { return "dock" }
    let dock = AXUIElementCreateApplication(pid)
    let opened = !overviewOpen(dock)
    if opened {
        guard runTool("/usr/bin/open",["-a","Mission Control"]) != nil else { return "dock" }
    }
    defer { if opened { closeOverview(dock) } }
    actionPause(0.45)
    for _ in 0..<24 {
        let live = liveSpaces(display)
        guard let index = live.firstIndex(where:{ $0["uuid"] as? String == uuid }) else { return "missing" }
        guard live[index]["fullscreen"] as? Bool == false,
              live.filter({ $0["fullscreen"] as? Bool == false }).count > 1 else { return "protected-space" }
        if let section = overviewSection(dock,screen), let spaces = child(section,"mc.spaces"), let list = child(spaces,"mc.spaces.list") {
            let items = children(list)
            if items.count == live.count {
                var actions:CFArray?
                AXUIElementCopyActionNames(items[index],&actions)
                if let remove = (actions as? [String])?.first(where: { $0.contains("RemoveDesktop") }),
                   AXUIElementPerformAction(items[index],remove as CFString) == .success {
                    for _ in 0..<40 {
                        actionPause(0.075)
                        let updated = liveSpaces(display)
                        if !updated.isEmpty && !updated.contains(where:{ $0["uuid"] as? String == uuid }) { return "ok" }
                    }
                    return "unconfirmed"
                }
            }
        }
        actionPause(0.075)
    }
    return "close-failed"
}

func createDesktop(_ display:String, _ screen:CGDirectDisplayID) -> String {
    let before = Set(liveSpaces(display).compactMap { $0["uuid"] as? String })
    guard !before.isEmpty, let pid = NSRunningApplication.runningApplications(withBundleIdentifier:"com.apple.dock").first?.processIdentifier else { return "missing" }
    let dock = AXUIElementCreateApplication(pid)
    let opened = !overviewOpen(dock)
    if opened {
        guard runTool("/usr/bin/open",["-a","Mission Control"]) != nil else { return "dock" }
    }
    defer { if opened { closeOverview(dock) } }
    for _ in 0..<30 {
        actionPause(0.07)
        guard let section = overviewSection(dock,screen),
              let spaces = child(section,"mc.spaces"), let add = child(spaces,"mc.spaces.add") else { continue }
        guard AXUIElementPerformAction(add,kAXPressAction as CFString) == .success else { return "create-failed" }
        for _ in 0..<40 {
            actionPause(0.06)
            let added = liveSpaces(display).compactMap { $0["uuid"] as? String }.filter { !before.contains($0) }
            if added.count == 1 { return "created:" + added[0] }
        }
        return "unconfirmed"
    }
    return "create-failed"
}

func moveWindow(_ window:UInt32,_ space:UInt64) { PrivateAPI.moveWindow(window,toSpace:space) }
func windowSpaces(_ connection:Int32,_ mask:Int32,_ windows:CFArray) -> CFArray? {
    PrivateAPI.spaces(forWindows:windows as? [NSNumber] ?? []).map { $0 as CFArray }
}
func boardConnection() -> Int32 { PrivateAPI.connection() }

@available(macOS 14.0, *)
func desktopSnapshot(_ display:String,_ screen:CGDirectDisplayID,_ space:String,_ requestAccess:Bool) -> String {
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

func returnDesktop(_ spaces:[[String:Any]], leaving uuid:String) -> String? {
    let ordinary = spaces.compactMap { row -> String? in
        guard row["fullscreen"] as? Bool == false else { return nil }
        return row["uuid"] as? String
    }
    guard ordinary.count > 1, let index = ordinary.firstIndex(of:uuid) else { return nil }
    return ordinary[index == 0 ? 1 : index - 1]
}

// Remove exactly the requested thumbnail, then confirm the chosen desktop is current.
func closeAndReturn(_ display:String,_ screen:CGDirectDisplayID,_ uuid:String) -> String {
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
        guard runTool("/usr/bin/open",["-a","/System/Applications/Mission Control.app"]) != nil else { return "dock" }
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
            actionPause(0.05)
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
                actionPause(0.04)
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
            actionPause(0.035)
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
func occupiedDesktops() -> Set<NSNumber>? {
    guard let windows = CGWindowListCopyWindowInfo([.optionAll,.excludeDesktopElements],0) as? [[String:Any]] else { return nil }
    let ids = windows.compactMap { row -> NSNumber? in
        guard row[kCGWindowLayer as String] as? Int == 0,
              let rect = row[kCGWindowBounds as String] as? NSDictionary,
              let frame = CGRect(dictionaryRepresentation:rect), frame.width > 1, frame.height > 1 else { return nil }
        return row[kCGWindowNumber as String] as? NSNumber
    }
    if ids.isEmpty { return [] }
    guard let spaces = windowSpaces(boardConnection(),7,ids as CFArray) as? [NSNumber] else { return nil }
    return Set(spaces)
}

func openEmptyDesktop(_ display:String,_ screen:CGDirectDisplayID) -> String {
    guard let occupied = occupiedDesktops() else { return "desktop-inventory" }
    let spaces = liveSpaces(display)
    guard let current = spaces.firstIndex(where:{ $0["current"] as? Bool == true }) else { return "missing" }
    let empty = spaces.indices.filter { index in
        guard spaces[index]["fullscreen"] as? Bool == false, let id = spaces[index]["managedID"] as? NSNumber,
              id.uint64Value > 0 else { return false }
        return !occupied.contains(id)
    }
    let other = empty.filter { $0 != current }.min { abs($0-current) < abs($1-current) }
    guard let index = other ?? empty.first, let uuid = spaces[index]["uuid"] as? String else { return "no-empty-desktop" }
    if index != current {
        guard AXIsProcessTrusted() else { return "accessibility" }
        let status = selectDesktop(display,uuid,preferSystemShortcut:true)
        guard ["ok","requested"].contains(status), liveSpaces(display).contains(where:{ $0["uuid"] as? String == uuid && $0["current"] as? Bool == true }) else { return "unconfirmed" }
        guard let now = occupiedDesktops() else { return "desktop-inventory" }
        if let id = spaces[index]["managedID"] as? NSNumber, now.contains(id) { return "desktop-became-busy" }
    }
    return "selected:" + uuid
}

func runDesktopAction(_ display:String,_ action:String) -> String {
    guard let screen = displayNumber(display) else { return "missing" }
    let preview = action.split(separator:"/").map(String.init)
    if preview.count == 2, ["snapshot","snapshot-request"].contains(preview[0]) {
        if #available(macOS 14.0, *) { return desktopSnapshot(display,screen,preview[1],preview[0] == "snapshot-request") }
        return "unsupported"
    }
    guard AXIsProcessTrusted() else { return "accessibility" }
    if action == "empty-desktop" { return openEmptyDesktop(display,screen) }
    if action == "create" { return createDesktop(display,screen) }
    let parts = action.split(separator:"/").map(String.init)
    if parts.count == 2, parts[0] == "close-and-return" { return closeAndReturn(display,screen,parts[1]) }
    if parts.count == 2, parts[0] == "claude-code-tab" { return openClaudeCode(display,screen,parts[1]) }
    if parts.count == 2, parts[0] == "close" { return closeDesktop(display,screen,parts[1]) }
    guard parts.count == 2, ["claude","codex","youtube"].contains(parts[0]) else { return "invalid" }
    return openDesktopApp(parts[0],display,screen,parts[1])
}

// The authenticated peer listener replies immediately. The sender polls the
// same operation ID; retransmitted packets never create a second desktop.
let actionLock = NSLock()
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
    // Same queue, same timeout as a hub command: one Space action at a time on this Mac.
    ActionRunner.shared.run(id:id,timeout:45,work:{ runDesktopAction(parts[1],parts[2]) }) { result in
        actionLock.lock(); lastAction = (id,result ?? "timeout"); actionLock.unlock()
    }
    return "running"
}

func boardAction(_ side:String,_ machine:String,_ display:String,_ action:String) -> [String:Any] {
    let local = side == "local"
    var status:String
    if local {
        guard machine == deskMachineName() else { return ["error":"missing"] }
        status = runDesktopAction(display,action)
    } else {
        guard let first = readPeer(), first["machine"] as? String == machine else { return ["error":"offline"] }
        if action.hasPrefix("snapshot"), first["snapshotVersion"] as? Int != 1 { return ["error":"upgrade"] }
        guard first["desktopActions"] as? Int == 1 else { return ["error":"upgrade"] }
        let id = UUID().uuidString
        guard let reply = SpacePeer.sender?.request(type:"desktop-action",body:"\(id):\(display):\(action)",attempts:3) else { return ["error":"offline"] }
        status = reply
        for _ in 0..<110 {
            if status != "running" { break }
            actionPause(0.16)
            if let reply = SpacePeer.sender?.request(type:"desktop-action",body:id) { status = reply }
        }
        if action.hasPrefix("snapshot"), status.hasPrefix("chunks:"),
           let count = Int(status.dropFirst(7)), (1...16).contains(count) {
            var payload = ""
            for index in 0..<count {
                guard let chunk = SpacePeer.sender?.request(type:"desktop-action",body:"\(id):part:\(index)",attempts:3),
                      !chunk.isEmpty, chunk.count <= 896 else { return ["error":"offline"] }
                payload += chunk
            }
            status = "jpeg:" + payload
        }
    }
    if action.hasPrefix("snapshot"), status.hasPrefix("jpeg:") { return ["jpeg":String(status.dropFirst(5))] }
    guard status == "ok" || status.hasPrefix("created:") || status.hasPrefix("selected:") else { return ["error":status] }
    let created = status.hasPrefix("created:") ? String(status.dropFirst("created:".count)) : nil
    for _ in 0..<24 {
        guard var reading = local ? deskRead() : readPeer() else { return ["error":"unconfirmed"] }
        let displays = reading["displays"] as? [[String:Any]] ?? []
        let spaces = displays.first { $0["uuid"] as? String == display }?["spaces"] as? [[String:Any]] ?? []
        let includesCreated = created.map { id in spaces.contains { $0["uuid"] as? String == id } } ?? true
        if reading["overview"] as? Bool != true && includesCreated {
            reading.removeValue(forKey:"usage")
            reading["local"] = local
            if status.hasPrefix("selected:") { return ["reading":reading,"selected":String(status.dropFirst("selected:".count))] }
            if let created { return ["reading":reading,"created":created] }
            return ["reading":reading]
        }
        actionPause(0.12)
    }
    return ["error":"unconfirmed"]
}
