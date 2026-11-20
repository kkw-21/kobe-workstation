// Switch the selected physical display through the Dock's Mission Control accessibility controls.
import AppKit
import ApplicationServices
import Carbon.HIToolbox
import ScreenCaptureKit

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

// Newer macOS exposes mc.display on WindowManager, older versions under Dock's mc.
private func overviewSections(_ dock: AXUIElement) -> [AXUIElement] {
    let manager = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.WindowManager")
        .first.map { AXUIElementCreateApplication($0.processIdentifier) }
    let modern = manager.map(children) ?? []
    let legacy = child(dock, "mc").map(children) ?? []
    return (modern + legacy).filter { attribute($0, "AXIdentifier") as? String == "mc.display" || attribute($0, "AXDisplayID") != nil }
}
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

private func displayNumber(_ display:String) -> CGDirectDisplayID? {
    NSScreen.screens.compactMap { $0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID }.first { number in
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(number)?.takeRetainedValue() else { return false }
        return CFUUIDCreateString(nil, uuid) as String == display
    }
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
    let screen = displayNumber(display)
    guard let screen else { return "missing" }
    let opened = !overviewOpen(dock)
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

func switchFromBoard(_ side: String, _ machine: String, _ display: String, _ space: String) -> [String: Any] {
    if space == "create" || space.contains("/") {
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
            for _ in 0..<600 {
                if let data = try? Data(contentsOf:reply), let result = try JSONSerialization.jsonObject(with:data) as? [String:Any] { return result }
                Thread.sleep(forTimeInterval:0.05)
            }
        } catch { return ["error":"ipc"] }
        return ["error":"ipc"]
    }
}

// The Mission Control thumbnail exposes AXRemoveDesktop for ordinary Spaces.
private func closeDesktop(_ display:String,_ screen:CGDirectDisplayID,_ uuid:String) -> String {
    guard let pid = NSRunningApplication.runningApplications(withBundleIdentifier:"com.apple.dock").first?.processIdentifier else { return "dock" }
    let dock = AXUIElementCreateApplication(pid)
    let opened = !overviewOpen(dock)
    if opened {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath:"/usr/bin/open")
        proc.arguments = ["-a","Mission Control"]
        do { try proc.run(); proc.waitUntilExit() } catch { return "dock" }
    }
    defer { if opened { closeOverview(dock) } }
    Thread.sleep(forTimeInterval:0.45)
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
                        Thread.sleep(forTimeInterval:0.075)
                        let updated = liveSpaces(display)
                        if !updated.isEmpty && !updated.contains(where:{ $0["uuid"] as? String == uuid }) { return "ok" }
                    }
                    return "unconfirmed"
                }
            }
        }
        Thread.sleep(forTimeInterval:0.075)
    }
    return "close-failed"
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

@_silgen_name("_AXUIElementGetWindow") private func windowNumber(_ el:AXUIElement,_ id:UnsafeMutablePointer<CGWindowID>) -> AXError
private func windowID(_ el:AXUIElement) -> CGWindowID? {
    var id:CGWindowID = 0
    return windowNumber(el,&id) == .success && id != 0 ? id : nil
}

private func center(_ el:AXUIElement) -> CGPoint? {
    guard let p = attribute(el,"AXPosition"), let s = attribute(el,"AXSize") else { return nil }
    var origin = CGPoint.zero, size = CGSize.zero
    guard AXValueGetValue(unsafeDowncast(p,to:AXValue.self),.cgPoint,&origin),
          AXValueGetValue(unsafeDowncast(s,to:AXValue.self),.cgSize,&size), size.width > 0 else { return nil }
    return CGPoint(x:origin.x+size.width/2,y:origin.y+size.height/2)
}

private func moveViaOverview(_ display:String,_ screen:CGDirectDisplayID,_ space:String,_ title:String) -> Bool {
    guard let dockPID = NSRunningApplication.runningApplications(withBundleIdentifier:"com.apple.dock").first?.processIdentifier else { return false }
    let dock = AXUIElementCreateApplication(dockPID)
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath:"/usr/bin/open")
    proc.arguments = ["-a","Mission Control"]
    do { try proc.run();proc.waitUntilExit() } catch { return false }
    defer { closeOverview(dock) }
    Thread.sleep(forTimeInterval:0.5)
    // macOS 27 lists window thumbnails directly under the display section.
    guard let section = overviewSection(dock,screen),
          let spaces = child(section,"mc.spaces"), let list = child(spaces,"mc.spaces.list") else { return false }
    let thumbnails = (child(section,"mc.windows").map(children) ?? children(section)).filter { attribute($0,"AXTitle") as? String == title }
    let live = liveSpaces(display)
    guard thumbnails.count == 1, let start = center(thumbnails[0]), children(list).count == live.count,
          let index = live.firstIndex(where:{ $0["uuid"] as? String == space }) else { return false }
    let previous = CGEvent(source:nil)?.location
    defer { if let previous { CGWarpMouseCursorPosition(previous) } }
    func mouse(_ type:CGEventType,_ point:CGPoint) {
        CGEvent(mouseEventSource:nil,mouseType:type,mouseCursorPosition:point,mouseButton:.left)?.post(tap:.cghidEventTap)
        Thread.sleep(forTimeInterval:0.04)
    }
    mouse(.mouseMoved,start)
    mouse(.leftMouseDown,start)
    var position = start
    defer { mouse(.leftMouseUp,position) }
    let items = children(list)
    guard items.indices.contains(index), var end = center(items[index]) else { return false }
    for i in 1...20 {
        if i == 18 {
            Thread.sleep(forTimeInterval:0.25)
            let items = children(list)
            guard items.indices.contains(index), let updated = center(items[index]) else { return false }
            end = updated
        }
        let t = CGFloat(i)/20
        position = CGPoint(x:start.x+(end.x-start.x)*t,y:start.y+(end.y-start.y)*t)
        mouse(.leftMouseDragged,position)
    }
    Thread.sleep(forTimeInterval:0.25)
    return true
}

@_silgen_name("boardMoveWindow") private func moveWindow(_ window:UInt32,_ space:UInt64)
@_silgen_name("CGSCopySpacesForWindows") private func windowSpaces(_ connection:Int32,_ mask:Int32,_ windows:CFArray) -> CFArray
@_silgen_name("CGSMainConnectionID") private func boardConnection() -> Int32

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

private func openDesktopApp(_ kind:String,_ display:String,_ screen:CGDirectDisplayID,_ space:String) -> String {
    guard let target = liveSpaces(display).first(where: { $0["uuid"] as? String == space }) else { return "missing" }
    guard target["fullscreen"] as? Bool != true else { return "fullscreen" }
    let bundles = ["claude":"com.anthropic.claudefordesktop","codex":"com.openai.codex","youtube":"com.google.Chrome"]
    guard let bundle = bundles[kind] else { return "invalid" }
    guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier:bundle) else { return "not-installed" }
    let selected = selectDesktop(display,space)
    guard ["ok","requested"].contains(selected) else { return selected }
    func current() -> Bool { liveSpaces(display).contains { $0["current"] as? Bool == true && $0["uuid"] as? String == space } }
    for _ in 0..<30 where !current() { Thread.sleep(forTimeInterval:0.05) }
    guard current() else { return "unconfirmed" }
    if NSRunningApplication.runningApplications(withBundleIdentifier:bundle).isEmpty {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        NSWorkspace.shared.openApplication(at:url,configuration:config)
    }
    for _ in 0..<60 {
        Thread.sleep(forTimeInterval:0.1)
        guard let pid = NSRunningApplication.runningApplications(withBundleIdentifier:bundle).first?.processIdentifier else { continue }
        if kind != "youtube" {
            NSRunningApplication(processIdentifier:pid)?.activate(options:[])
            Thread.sleep(forTimeInterval:0.35)
        }
        let app = AXUIElementCreateApplication(pid)
        guard let menuBar = attribute(app,"AXMenuBar") else { continue }
        let menus = children(unsafeDowncast(menuBar,to:AXUIElement.self))
        func menuItem(_ titles:[String]) -> AXUIElement? {
            menus.flatMap({ children($0) }).flatMap({ children($0) }).first { titles.contains(attribute($0,"AXTitle") as? String ?? "") }
        }
        // Claude's Chat mode reuses its main window. Its Code mode exposes
        // a separate native session window and leaves other sessions open.
        let titles = kind == "claude" ? ["New Session in New Window","在新窗口中新建会话","在新窗口中创建新会话"] : ["New Window","新建窗口","新窗口"]
        let item = menuItem(titles)
        // Switching the app to Code here would navigate an existing window.
        if kind == "claude", item == nil, menuItem(["New Chat","新建聊天","新对话"]) != nil { return "claude-code-window" }
        if kind != "youtube" && item == nil { continue }
        func windows() -> [AXUIElement] { attribute(app,"AXWindows") as? [AXUIElement] ?? [] }
        // Include off-Space windows even if AX does not currently enumerate them.
        let existing = (CGWindowListCopyWindowInfo(.optionAll,kCGNullWindowID) as? [[String:Any]] ?? []).filter { ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid }
        let before = Set(existing.compactMap { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value })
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
            let candidate = windows().first(where:{ attribute($0,"AXSubrole") as? String == "AXStandardWindow" && windowID($0).map { !before.contains($0) } == true })
            guard let window = candidate, let id = windowID(window) else { continue }
            let bounds = CGDisplayBounds(screen)
            var pos = CGPoint(x:bounds.minX+28,y:bounds.minY+48)
            if let value = AXValueCreate(.cgPoint,&pos) { AXUIElementSetAttributeValue(window,kAXPositionAttribute as CFString,value) }
            Thread.sleep(forTimeInterval:0.15)
            guard let managed = target["managedID"] as? NSNumber, managed.uint64Value > 0 else { return "missing" }
            func placed() -> Bool {
                (windowSpaces(boardConnection(),7,[NSNumber(value:id)] as CFArray) as? [NSNumber] ?? []).contains(managed)
            }
            if !placed() { moveWindow(id,managed.uint64Value) }
            for _ in 0..<16 where !placed() { Thread.sleep(forTimeInterval:0.05) }
            if !placed() {
                let ids = windowSpaces(boardConnection(),7,[NSNumber(value:id)] as CFArray) as? [NSNumber] ?? []
                guard let source = liveSpaces(display).first(where:{ ($0["managedID"] as? NSNumber).map(ids.contains) == true }),
                      let sourceUUID = source["uuid"] as? String, let title = attribute(window,"AXTitle") as? String,
                      !title.isEmpty else { return "placement" }
                _ = selectDesktop(display,sourceUUID)
                NSRunningApplication(processIdentifier:pid)?.activate(options:[])
                AXUIElementPerformAction(window,kAXRaiseAction as CFString)
                Thread.sleep(forTimeInterval:0.25)
                guard moveViaOverview(display,screen,space,title) else { return "placement" }
            }
            for _ in 0..<10 where !placed() { Thread.sleep(forTimeInterval:0.05) }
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
    return matches() ? result : "inactive"
}

private func runDesktopAction(_ display:String,_ action:String) -> String {
    guard let screen = displayNumber(display) else { return "missing" }
    let preview = action.split(separator:"/").map(String.init)
    if preview.count == 2, ["snapshot","snapshot-request"].contains(preview[0]) {
        if #available(macOS 14.0, *) { return desktopSnapshot(display,screen,preview[1],preview[0] == "snapshot-request") }
        return "unsupported"
    }
    guard AXIsProcessTrusted() else { return "accessibility" }
    if action == "create" { return createDesktop(display,screen) }
    let parts = action.split(separator:"/").map(String.init)
    if parts.count == 2, parts[0] == "close" { return closeDesktop(display,screen,parts[1]) }
    guard parts.count == 2, ["claude","codex","youtube"].contains(parts[0]) else { return "invalid" }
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
    guard status == "ok" || status.hasPrefix("created:") else { return ["error":status] }
    guard var reading = local ? deskRead() : readPeer() else { return ["error":"unconfirmed"] }
    reading.removeValue(forKey:"usage")
    reading["local"] = local
    return ["reading":reading,"created":String(status.dropFirst("created:".count))]
}
