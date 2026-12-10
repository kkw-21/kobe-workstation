import AppKit
import ApplicationServices
import Foundation

/// One authenticated connection per receiving Mac and accessory channel. Motion
/// timestamps are converted to the sender's monotonic clock, without clock sync.
private final class AccessoryTarget {
    let sender: PeerSender
    let name: String
    private let lane: DispatchQueue
    private let gate = DispatchSemaphore(value: 1)
    private let lock = NSLock()
    private var movement: Double?
    private var heard = -Double.infinity
    private var timer: DispatchSourceTimer?

    init(_ config: PeerConfig) {
        sender = PeerSender(config: config)
        name = config.peerHost
        lane = DispatchQueue(label: "workstation.motion." + name)
    }

    var sample: (motion: Double?, heard: Double) {
        lock.lock()
        defer { lock.unlock() }
        return (movement, heard)
    }

    func start() {
        let timer = DispatchSource.makeTimerSource(queue: lane)
        timer.schedule(deadline: .now(), repeating: .milliseconds(150), leeway: .milliseconds(15))
        timer.setEventHandler { [weak self] in self?.tick() }
        self.timer = timer
        timer.resume()
    }

    private var rests = 0

    /// Asks at the full rate only while there is a pointer to follow: someone
    /// is at this Mac's keyboard or mouse, or the pointer moved on that Mac a
    /// moment ago (Universal Control hides this Mac's own input while the
    /// pointer is away). Otherwise it asks every couple of seconds, which is
    /// enough to notice the pointer moving over there; a press always asks
    /// for itself.
    private func tick() {
        let now = ProcessInfo.processInfo.systemUptime
        if accessoryPersonIsHere() || now - (sample.motion ?? -.infinity) < 20 {
            rests = 0
        } else {
            rests += 1
            guard rests >= 13 else { return }
            rests = 0
        }
        refresh()
    }

    /// True when the last answer is too old to send a press by.
    func stale(at now: Double) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return now - heard >= 1
    }

    func refresh(_ group: DispatchGroup? = nil) {
        guard gate.wait(timeout: .now()) == .success else { return }
        group?.enter()
        lane.async { [self] in
            defer { gate.signal(); group?.leave() }
            let start = ProcessInfo.processInfo.systemUptime
            let reply = sender.request(type: "ping", body: sender.config.accessoriesOnly ? "motion" : "display")
            let end = ProcessInfo.processInfo.systemUptime
            guard let reply, end - start < 0.35 else { return }
            lock.lock()
            defer { lock.unlock() }
            if reply == "waiting" { heard = end; return }
            guard let idle = peerParsePointer(reply)?.idleMs, idle >= 0 else { return }
            let measured = (start + end) / 2 - Double(idle) / 1000
            // Repeated samples of a stationary cursor must not win an arbitration
            // merely because this packet took a different amount of time.
            if measured > (movement ?? -.infinity) + 0.012 { movement = measured }
            heard = end
        }
    }
}

/// Input this Mac itself received in the last few seconds.
private func accessoryPersonIsHere() -> Bool {
    CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: CGEventType(rawValue: ~0)!) < 20
}

private func controlledViewer() -> String? {
    guard let app = NSWorkspace.shared.frontmostApplication, app.bundleIdentifier == "com.apple.ScreenSharing",
          let point = CGEvent(source: nil)?.location else { return nil }
    let ax = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetMessagingTimeout(ax, 0.08)
    func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success ? value : nil
    }
    var hit: AXUIElement?
    guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &hit) == .success,
          let hit else { return nil }
    var pid: pid_t = 0
    guard AXUIElementGetPid(hit, &pid) == .success, pid == app.processIdentifier,
          attribute(hit, "AXRole") as? String == "AXSharedScreen",
          (attribute(hit, "AXValue") as? NSNumber)?.boolValue == true,
          let window = attribute(hit, "AXWindow") else { return nil }
    let title = attribute(hit, "AXTitle") as? String
    let windowTitle = attribute(window as! AXUIElement, "AXTitle") as? String
    let document = (attribute(window as! AXUIElement, "AXDocument") as? String).flatMap(URL.init(string:))
    let fileName = document?.isFileURL == true && document?.pathExtension == "vncloc" ? document?.deletingPathExtension().lastPathComponent : nil
    return [title, windowTitle, fileName].compactMap { $0?.lowercased() }.first { ["starbase","starbase.local"].contains($0) }
}

final class AccessoryRouter {
    static let shared = AccessoryRouter()
    private static let directory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/kobe-workstation")
    private var targets: [AccessoryTarget] = []

    static func configureRole() {
        let receiver = directory.appendingPathComponent("accessory-receiver.conf")
        if FileManager.default.fileExists(atPath: receiver.path) {
            var config = PeerConfig.load(path: receiver.path)
            config.accessoriesOnly = true
            peerConfig = config
        } else if peerConfig.role == "off",
                  let peers = try? FileManager.default.contentsOfDirectory(atPath: directory.appendingPathComponent("accessory-peers").path),
                  peers.contains(where: { $0.hasSuffix(".conf") }) {
            peerConfig.role = "sender"
        }
    }

    func start() {
        guard peerConfig.role == "sender" else { return }
        let dir = Self.directory.appendingPathComponent("accessory-peers")
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        var seen = Set<String>()
        for file in files.sorted(by: { $0.path < $1.path }) where file.pathExtension == "conf" {
            var config = PeerConfig.load(path: file.path)
            guard config.role == "sender", !config.secret.isEmpty, !config.peerHost.isEmpty,
                  config.port < UInt16.max, seen.insert(config.peerHost.lowercased()).inserted else { continue }
            config.accessoriesOnly = true
            targets.append(AccessoryTarget(config))
        }
        guard !targets.isEmpty else { return }
        if !peerConfig.peerHost.isEmpty, !peerConfig.secret.isEmpty, !seen.contains(peerConfig.peerHost.lowercased()) {
            targets.append(AccessoryTarget(peerConfig))
        }
        PeerPointer.shared.start()
        for target in targets { target.start() }
        peerLog("accessory routing: " + targets.map(\.name).joined(separator: ", "))
    }

    private func record(_ button: String, _ target: String, _ outcome: String) {
        let message = [button, target, outcome].joined(separator: " · ")
        let file = Self.directory.appendingPathComponent(peerChannel == 1 ? "last-mouse-route" : "last-vn11-route")
        try? (message + "\n").write(to: file, atomically: true, encoding: .utf8)
        peerLog("route " + message)
    }

    func forward(_ button: String) -> Bool {
        guard peerConfig.role == "sender" else { return false }
        guard !targets.isEmpty else { return peerForward(button: button) }
        guard accessoryButtonAllowed(button, channel: peerChannel) else { return false }
        let group = DispatchGroup()
        for target in targets { target.refresh(group) }
        // After a quiet spell nothing recent is known about a Mac that has not
        // answered yet, so this one press waits for it as long as a press may.
        if group.wait(timeout: .now() + .milliseconds(65)) == .timedOut,
           targets.contains(where: { $0.stale(at: ProcessInfo.processInfo.systemUptime) }) {
            _ = group.wait(timeout: .now() + .milliseconds(185))
        }
        let now = ProcessInfo.processInfo.systemUptime
        let local = PeerPointer.shared.movementIdleMs.map { now - Double($0) / 1000 } ?? -.infinity
        let samples = targets.map { ($0, $0.sample) }
        let recent = samples.compactMap { entry in entry.1.motion.map { (entry.0, $0) } }.max { $0.1 < $1.1 }
        var winner = recent.flatMap { $0.1 > local + 0.012 ? $0.0 : nil }
        // The local and remote cursors can move together over a controlling
        // Screen Sharing canvas. Only consider that canvas at the local cursor.
        if local >= (recent?.1 ?? -.infinity) - 0.12, let host = controlledViewer(),
           let viewer = targets.first(where: { $0.name.lowercased() == host || $0.name.lowercased() == host + ".local" }),
           winner == nil || winner === viewer {
            winner = viewer
        }
        guard let winner else {
            record(button, "本机", "local")
            return false
        }
        guard now - winner.sample.heard < 1 else {
            record(button, winner.name, "unavailable")
            return true
        }
        let reply = winner.sender.request(type: "evt", body: "\(button):tap:\(peerForcedIdleMs)", attempts: 3)
        record(button, winner.name, reply ?? "unconfirmed")
        return true
    }
}
