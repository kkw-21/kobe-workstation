// Switch the selected physical display through the Dock's Mission Control accessibility controls.
import AppKit
import ApplicationServices

private func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success else { return nil }
    return value
}

private func children(_ element: AXUIElement) -> [AXUIElement] {
    attribute(element, "AXChildren") as? [AXUIElement] ?? []
}

private func child(_ element: AXUIElement, _ id: String) -> AXUIElement? {
    children(element).first { attribute($0, "AXIdentifier") as? String == id }
}

private func liveSpaces(_ display: String) -> [[String: Any]] {
    let screens = deskRead()["displays"] as? [[String: Any]] ?? []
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
        guard let cursor = CGEvent(source:nil)?.location, bounds.contains(cursor),
              flickSpace(direction:step, at:cursor) else { return false }
        index += step
        let expected = spaces[index]["uuid"] as? String
        var arrived = false
        for _ in 0..<40 {
            Thread.sleep(forTimeInterval:0.012)
            let current = liveSpaces(display).first { $0["current"] as? Bool == true }
            if current?["uuid"] as? String == expected { arrived = true; break }
        }
        if !arrived { return false }
    }
    return true
}

// Called on the AppKit thread. Verify both the physical display and the Space identity
// again after Mission Control opens: a Space may move while the animation runs.
func selectDesktop(_ display: String, _ space: String) -> String {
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
    let screen = NSScreen.screens.compactMap { $0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID }.first { number in
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(number)?.takeRetainedValue() else { return false }
        return CFUUIDCreateString(nil, uuid) as String == display
    }
    guard let screen else { return "missing" }
    let opened = child(dock, "mc") == nil
    let version = ProcessInfo.processInfo.operatingSystemVersion
    if opened && version.majorVersion == 26 && version.minorVersion >= 6,
       quickSelect(display, screen, space) { return "requested" }
    if opened {
        let app = Process()
        app.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        app.arguments = ["-a", "Mission Control"]
        do { try app.run(); app.waitUntilExit() } catch { return "dock" }
    }
    Thread.sleep(forTimeInterval: 0.45)
    for _ in 0..<24 {
        Thread.sleep(forTimeInterval: 0.075)
        guard let mc = child(dock, "mc"),
              let section = children(mc).first(where: { (attribute($0, "AXDisplayID") as? NSNumber)?.uint32Value == screen }),
              let spaces = child(section, "mc.spaces"), let list = child(spaces, "mc.spaces.list") else { continue }
        let items = children(list)
        let reading = liveSpaces(display)
        guard items.count == reading.count, let index = reading.firstIndex(where: { $0["uuid"] as? String == space }) else { continue }
        if AXUIElementPerformAction(items[index], kAXPressAction as CFString) == .success { return "requested" }
    }
    if opened, child(dock, "mc") != nil {
        DistributedNotificationCenter.default().postNotificationName(Notification.Name("com.apple.expose.awake"), object:nil, userInfo:nil, deliverImmediately:true)
    }
    return "mission-control"
}

private func readPeer() -> [String: Any]? {
    guard let reply = PeerSender.shared.request(type: "desk", body: "-", attempts: 3),
          let data = Data(base64Encoded: reply) else { return nil }
    return (try? JSONSerialization.jsonObject(with:data)) as? [String: Any]
}

func switchFromBoard(_ side: String, _ machine: String, _ display: String, _ space: String) -> [String: Any] {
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
        } else { status = selectDesktop(display, space) }
    }
    guard ["ok","requested"].contains(status) else { return ["error":status] }
    for _ in 0..<24 {
        if var reading = read(), target(reading)?["current"] as? Bool == true {
            reading.removeValue(forKey:"usage")
            reading["local"] = !remote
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
            let answer = switchFromBoard(request.side, request.machine, request.display, request.space)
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
            for _ in 0..<180 {
                if let data = try? Data(contentsOf:reply), let result = try JSONSerialization.jsonObject(with:data) as? [String:Any] { return result }
                Thread.sleep(forTimeInterval:0.05)
            }
        } catch { return ["error":"ipc"] }
        return ["error":"ipc"]
    }
}
