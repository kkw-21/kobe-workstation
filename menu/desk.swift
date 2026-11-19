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

/// One reading of this Mac. Main thread only (NSScreen). Coordinates are
/// AppKit's: points, y growing upward, origin at the main display.
func deskRead() -> [String: Any] {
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
            return ["uuid": uuid, "managedID": (space["ManagedSpaceID"] ?? space["id64"]) as? NSNumber ?? 0, "fullscreen": (space["type"] as? Int ?? 0) != 0, "current": uuid == current]
        }
        displays.append(display)
    }
    displays.sort { ($0["x"] as? Int ?? 0, $0["y"] as? Int ?? 0) < ($1["x"] as? Int ?? 0, $1["y"] as? Int ?? 0) }
    return ["snapshotVersion": 1, "desktopActions": 1, "spaceControl": AXIsProcessTrusted(), "machine": deskMachineName(), "rev": installedVersion(), "displays": displays]
}

private let deskLock = NSLock()
nonisolated(unsafe) private var deskLocal: Data?

/// Main thread: take a fresh reading for the other threads to use.
func deskRefresh() {
    var reading = deskRead()
    if let usage = usageReading() { reading["usage"] = usage }     // account usage rides along (usage.swift)
    guard let data = try? JSONSerialization.data(withJSONObject: reading, options: [.sortedKeys]) else { return }
    deskLock.lock()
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

private func deskPost(_ slot: String, _ reading: Data, local: Bool) {
    if let last = deskPosted[slot], last.reading == reading, Date().timeIntervalSince(last.at) < 30 { return }
    guard var object = (try? JSONSerialization.jsonObject(with: reading)) as? [String: Any],
          let url = URL(string: peerConfig.boardURL + "/api/board/machine") else { return }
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
    if let own = deskLocalReading() { deskPost("local", own, local: true) }
    guard askPeer, let reply = PeerSender.shared.request(type: "desk", body: "-"),
          let reading = Data(base64Encoded: reply) else { return }
    deskPost("peer", reading, local: false)
}
