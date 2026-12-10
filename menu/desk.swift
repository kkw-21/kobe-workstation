// Desk: this Mac's displays and Mission Control desktops, reported to the TRMNL
// board (the e-ink dashboard), which runs on the sender Mac.
//
// Each menu reads its own Mac every few seconds. The receiver's menu hands its
// reading to the sender's over the peer link (a "desk" request on the menus'
// channel); the sender's menu posts both readings to the board on localhost.
// So the receiver needs nothing installed or configured beyond this app, and
// the board is never reachable from the network for this.
//
// Desktops are read with the WindowServer call Mission Control tools use
// (CGSCopyManagedDisplaySpaces). It is private API but needs no privacy grant.

import AppKit

@_silgen_name("CGSMainConnectionID") private func CGSMainConnectionID() -> Int32
@_silgen_name("CGSCopyManagedDisplaySpaces") private func CGSCopyManagedDisplaySpaces(_ cid: Int32) -> CFArray

/// The commit this install was built from, written by update.sh. "" if unknown.
func installedVersion() -> String {
    ((try? String(contentsOfFile: "\(installDir)/version", encoding: .utf8)) ?? "")
        .trimmingCharacters(in: .whitespacesAndNewlines)
}

/// "Max (4)" and "Max" are the same Mac: macOS appends a number when it sees
/// its own name on the network.
func deskMachineName() -> String {
    let raw = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
    return raw.replacingOccurrences(of: #"\s*\(\d+\)$"#, with: "", options: .regularExpression)
}

// The first ordinary desktop can have an empty UUID. WindowServer supplies
// the same managed ID in Spaces and Current Space for that desktop.
private func deskSpaceID(_ space: [String: Any]) -> String? {
    if let uuid = space["uuid"] as? String, !uuid.isEmpty { return uuid }
    guard let id = (space["ManagedSpaceID"] ?? space["id64"]) as? NSNumber else { return nil }
    return "managed-\(id.stringValue)"
}

@_silgen_name("_AXUIElementGetWindow") private func windowNumber(_ el:AXUIElement,_ id:UnsafeMutablePointer<CGWindowID>) -> AXError
func windowID(_ el:AXUIElement) -> CGWindowID? {
    var id:CGWindowID = 0
    return windowNumber(el,&id) == .success && id != 0 ? id : nil
}

// A full-screen Space (type 4) lists its windows in TileSpaces: one tile for a
// full-screen app, two for Split View. Accessibility cannot confirm them: an
// app's AX window list leaves out its full-screen window while that Space is
// off screen, so such a Space was only recognised while it was the one in
// view. WindowServer lists the window with its owner on every Space, and
// needs no privacy grant for that.
private func fullscreenApps(_ space: [String: Any]) -> [String] {
    guard space["type"] as? Int == 4 else { return [] }
    let listed = (space["TileLayoutManager"] as? [String: Any])?["TileSpaces"] as? [[String: Any]] ?? []
    return (listed.isEmpty ? [space] : listed).compactMap { tile -> String? in
        guard let pid = tile["pid"] as? pid_t, pid > 0,
              let owner = (tile["TileWindowID"] ?? tile["fs_wid"]) as? CGWindowID, owner != 0,
              let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], owner) as? [[String: Any]])?.first,
              info[kCGWindowOwnerPID as String] as? pid_t == pid else { return nil }
        let name = tile["appName"] as? String ?? NSRunningApplication(processIdentifier: pid)?.localizedName
            ?? info[kCGWindowOwnerName as String] as? String
        return name.map { String($0.prefix(40)) }
    }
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
    let bounds = NSScreen.screens.compactMap { screen in
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID).map(CGDisplayBounds)
    }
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
    return overviewSections(AXUIElementCreateApplication(dock.processIdentifier)).contains {
        attribute($0,"AXIdentifier") as? String == "mc.display"
    }
}

func currentSpaceID(on display:String, main:Bool) -> String? {
    let rows = CGSCopyManagedDisplaySpaces(CGSMainConnectionID()) as? [[String:Any]] ?? []
    let row = rows.first { entry in
        let id = entry["Display Identifier"] as? String
        return id == display || (main && id == "Main")
    }
    return (row?["Current Space"] as? [String:Any]).flatMap(deskSpaceID)
}

/// One reading of this Mac. Main thread only (NSScreen). Coordinates are
/// AppKit's: points, y growing upward, origin at the main display.
func deskRead(verifyWindows: Bool = true) -> [String: Any] {
    let inOverview = verifyWindows && deskOverviewVisible()
    var screens: [String: [String: Any]] = [:]
    var mainUUID = ""
    for screen in NSScreen.screens {
        guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
              let cf = CGDisplayCreateUUIDFromDisplayID(number)?.takeRetainedValue() else { continue }
        let uuid = CFUUIDCreateString(nil, cf) as String
        if CGDisplayIsMain(number) != 0 { mainUUID = uuid }
        screens[uuid] = [
            "uuid": uuid, "name": screen.localizedName,
            "x": Int(screen.frame.origin.x), "y": Int(screen.frame.origin.y),
            "w": Int(screen.frame.width), "h": Int(screen.frame.height),
            "builtin": CGDisplayIsBuiltin(number) != 0, "main": CGDisplayIsMain(number) != 0,
        ]
    }
    var displays: [[String: Any]] = []
    for entry in (CGSCopyManagedDisplaySpaces(CGSMainConnectionID()) as? [[String: Any]] ?? []) {
        var id = entry["Display Identifier"] as? String ?? ""
        if id == "Main" { id = mainUUID }
        guard var display = screens[id] else { continue }   // not connected right now
        let current = (entry["Current Space"] as? [String: Any]).flatMap(deskSpaceID)
        display["spaces"] = (entry["Spaces"] as? [[String: Any]] ?? []).compactMap { space -> [String: Any]? in
            guard let uuid = deskSpaceID(space) else { return nil }
            // Older peers and desktop actions use this bit to protect non-user Spaces.
            let special = space["type"] as? Int != 0
            var reading: [String: Any] = ["uuid": uuid, "managedID": (space["ManagedSpaceID"] ?? space["id64"]) as? NSNumber ?? 0, "fullscreen": special, "current": uuid == current]
            if special && verifyWindows {
                // "app" names what fills the Space; two names are a Split View.
                let apps = fullscreenApps(space)
                reading["appFullscreen"] = apps.count == 1
                if !apps.isEmpty { reading["app"] = apps.joined(separator: " + ") }
            }
            return reading
        }
        displays.append(display)
    }
    displays.sort { ($0["x"] as? Int ?? 0, $0["y"] as? Int ?? 0) < ($1["x"] as? Int ?? 0, $1["y"] as? Int ?? 0) }
    return ["notchRelay":1, "overview": inOverview || (verifyWindows && deskOverviewVisible()), "closeAndReturn": 1, "emptyDesktop": 1, "claudeCodeTab": 2, "snapshotVersion": 1, "desktopActions": 1, "spaceControl": AXIsProcessTrusted(), "machine": deskMachineName(), "rev": installedVersion(), "displays": displays]
}

private let deskLock = NSLock()
nonisolated(unsafe) private var deskLocal: Data?
nonisolated(unsafe) private var deskReadAt: Double = 0

/// Main thread: take a fresh reading for the other threads to use.
func deskRefresh() {
    let sampledAt = Date().timeIntervalSince1970
    var reading = deskRead()
    if let usage = usageReading() { reading["usage"] = usage }     // account usage rides along (usage.swift)
    guard let data = try? JSONSerialization.data(withJSONObject: reading, options: [.sortedKeys]) else { return }
    deskLock.lock()
    deskReadAt = sampledAt
    deskLocal = data
    deskLock.unlock()
}

private func deskLocalReading() -> Data? {
    deskLock.lock()
    defer { deskLock.unlock() }
    return deskLocal
}

/// Read on the main thread even when called by the UDP listener. Give the
/// listener a bounded wait if the UI is busy. A timeout yields no reading.
func deskEncoded() -> String {
    if Thread.isMainThread {
        deskRefresh()
    } else {
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            deskRefresh()
            done.signal()
        }
        guard done.wait(timeout: .now() + .milliseconds(peerConfig.timeoutMs)) == .success else { return "-" }
    }
    guard let text = deskLocalReading()?.base64EncodedString(), text.count < 8000 else { return "-" }
    return text
}

// What was last posted for each Mac, so an unchanged reading is posted only
// twice a minute (the board marks a Mac offline when its reports stop).
// Only touched on the menu's work queue.
nonisolated(unsafe) private var deskPosted: [String: (reading: Data, at: Date)] = [:]

private final class DeskFlag: @unchecked Sendable { var ok = false }

private func deskPost(_ slot: String, _ reading: Data, local: Bool, sampledAt: Double? = nil) {
    if let last = deskPosted[slot], last.reading == reading, Date().timeIntervalSince(last.at) < 30 { return }
    guard var object = (try? JSONSerialization.jsonObject(with: reading)) as? [String: Any],
          let url = URL(string: peerConfig.boardURL + "/api/board/machine") else { return }
    object["sampledAt"] = sampledAt
    object["local"] = local
    guard let body = try? JSONSerialization.data(withJSONObject: object) else { return }
    var request = URLRequest(url: url, timeoutInterval: 2)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = body
    let done = DispatchSemaphore(value: 0)
    let flag = DeskFlag()
    URLSession.shared.dataTask(with: request) { _, response, _ in
        flag.ok = (response as? HTTPURLResponse)?.statusCode == 200
        done.signal()
    }.resume()
    done.wait()
    // A failed post is forgotten, so the next round sends it again. The board
    // not running is normal and stays quiet.
    deskPosted[slot] = flag.ok ? (reading, Date()) : nil
}

/// Sender, on the work queue: post this Mac's desk and the other Mac's to the
/// board. `askPeer` is false until the other menu has shown it knows "desk";
/// an older one never answers, and unanswered requests would make the link
/// look down.
func deskReport(askPeer: Bool) {
    deskLock.lock()
    let (own, sampledAt) = (deskLocal, deskReadAt)
    deskLock.unlock()
    if let own { deskPost("local", own, local:true, sampledAt:sampledAt) }
    guard askPeer, let reply = PeerSender.shared.request(type: "desk", body: "-"),
          let reading = Data(base64Encoded: reply) else { return }
    deskPost("peer", reading, local: false)
    if let remote = try? JSONSerialization.jsonObject(with:reading) as? [String:Any],
       remote["notchRelay"] as? Int == 1 { exchangePeerNotch() }
}

private let notchDirectory = URL.applicationSupportDirectory.appendingPathComponent("TRMNL Workstation")

private func validNotchLease(_ data: Data) -> [String:Any]? {
    guard let object = try? JSONSerialization.jsonObject(with:data) as? [String:Any],
          let until = object["until"] as? Double,
          (0...65000).contains(until - Date().timeIntervalSince1970 * 1000),
          object["nonce"] is String else { return nil }
    return object
}

@MainActor private var lastEchoWake: String?

/// A verified request from the paired board may start Echo once per login.
/// Echo itself checks its local account and owns the login window and Keychain.
@MainActor private func wakeEchoForLogin(_ nonce: String) {
    guard lastEchoWake != nonce else { return }
    lastEchoWake = nonce
    let id = "com.echomem.desktop.local"
    guard NSRunningApplication.runningApplications(withBundleIdentifier:id).isEmpty else { return }
    let installed = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop/Echo Local.app")
    guard let url = Bundle(url:installed)?.bundleIdentifier == id ? installed
        : NSWorkspace.shared.urlForApplication(withBundleIdentifier:id) else { return }
    let config = NSWorkspace.OpenConfiguration()
    config.activates = false
    NSWorkspace.shared.openApplication(at:url, configuration:config) { _,_ in }
}

func receivePeerNotch(_ request: Data) -> Data? {
    guard let lease = validNotchLease(request), lease["machine"] as? String == deskMachineName() else { return nil }
    do {
        try FileManager.default.createDirectory(at:notchDirectory, withIntermediateDirectories:true, attributes:[.posixPermissions:0o700])
        try request.write(to:notchDirectory.appendingPathComponent("notch-request.json"), options:.atomic)
        if lease["promptLogin"] as? Bool == true, let nonce = lease["nonce"] as? String {
            DispatchQueue.main.async { wakeEchoForLogin(nonce) }
        }
        let response = try Data(contentsOf:notchDirectory.appendingPathComponent("notch-response.json"))
        guard let report = try JSONSerialization.jsonObject(with:response) as? [String:Any],
              report["nonce"] as? String == lease["nonce"] as? String else { return nil }
        return response
    } catch { return nil }
}

private func exchangePeerNotch() {
    guard let data = try? Data(contentsOf:notchDirectory.appendingPathComponent("peer-request.json")),
          validNotchLease(data) != nil, let query = sealNotch(data,direction:"request"),
          let reply = PeerSender.shared.request(type:"notch",body:query,attempts:1),
          let reading = openNotch(reply,direction:"response") else { return }
    try? reading.write(to:notchDirectory.appendingPathComponent("peer-response.json"), options:.atomic)
}
