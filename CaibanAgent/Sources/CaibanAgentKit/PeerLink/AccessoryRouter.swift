// Which Mac a press goes to when several can take it. Moved from shared/accessory_router.swift.
// One router per accessory channel (remote, mouse), as each old bridge had its own.
//
// Changes: the route of the last press is reported through `onRoute` (the hub gets it as an
// input.button event) instead of being written to ~/.config/kobe-workstation/last-*-route for the
// console to poll; the Screen Sharing host is matched against the configured Macs instead of one
// hard-coded name; and the idle back-off of the ask loop is the one in main (069be9d), because
// the bridges running today already have it.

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
    private var rests = 0

    init(_ config: PeerConfig, channel: UInt16) {
        sender = PeerSender(config: config, channel: channel)
        name = config.peerHost
        lane = DispatchQueue(label: "caiban.peer.motion.\(channel)." + name)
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

    /// Asks at the full rate only while there is a pointer to follow: someone
    /// is at this Mac's keyboard or mouse, or the pointer moved on that Mac a
    /// moment ago (Universal Control hides this Mac's own input while the
    /// pointer is away). Otherwise it asks every couple of seconds, which is
    /// enough to notice the pointer moving over there; a press always asks
    /// for itself.
    private func tick() {
        let now = ProcessInfo.processInfo.systemUptime
        if InputActivity.personIsHere() || now - (sample.motion ?? -.infinity) < 20 {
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

/// The Mac whose Screen Sharing canvas is under the pointer and being controlled, if it is one of `hosts`.
private func controlledViewer(_ hosts: Set<String>) -> String? {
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
    return [title, windowTitle, fileName].compactMap { $0?.lowercased() }.first { hosts.contains($0) }
}

public final class AccessoryRouter {
    public let channel: UInt16
    private let config: PeerConfig
    private let legacy: PeerSender
    private var targets: [AccessoryTarget] = []
    /// (button, target, outcome) of every press this router decided.
    public var onRoute: ((String, String, String) -> Void)?

    public init(channel: UInt16, config: PeerConfig, peers: [PeerConfig]) {
        self.channel = channel
        self.config = config
        legacy = PeerSender(config: config, channel: channel)
        guard config.role == "sender" else { return }
        targets = peers.map { AccessoryTarget($0, channel: channel) }
    }

    /// The one other Mac of the older two-Mac setup (peer.conf), asked where the pointer is.
    public var legacySender: PeerSender { legacy }
    public var targetNames: [String] { targets.map(\.name) }

    public func start() {
        guard config.role == "sender", !targets.isEmpty else { return }
        for target in targets { target.start() }
        peerLog("accessory routing (channel \(channel)): " + targets.map(\.name).joined(separator: ", "))
    }

    private func record(_ button: String, _ target: String, _ outcome: String) {
        peerLog("route " + [button, target, outcome].joined(separator: " · "))
        onRoute?(button, target, outcome)
    }

    /// True when another Mac took the press (or should have): the caller must not run it.
    public func forward(_ button: String) -> Bool {
        guard config.role == "sender" else { return false }
        guard !targets.isEmpty else {
            let handed = legacy.forward(button: button)
            onRoute?(button, handed ? config.peerHost : "本机", handed ? "handed-over" : "local")
            return handed
        }
        guard accessoryButtonAllowed(button, channel: channel) else { return false }
        let group = DispatchGroup()
        for target in targets { target.refresh(group) }
        // After a quiet spell nothing recent is known about a Mac that has not
        // answered yet, so this one press waits for it as long as a press may.
        if group.wait(timeout: .now() + .milliseconds(65)) == .timedOut,
           targets.contains(where: { $0.stale(at: ProcessInfo.processInfo.systemUptime) }) {
            _ = group.wait(timeout: .now() + .milliseconds(185))
        }
        let now = ProcessInfo.processInfo.systemUptime
        let local = PointerSampler.shared.movementIdleMs.map { now - Double($0) / 1000 } ?? -.infinity
        let samples = targets.map { ($0, $0.sample) }
        let recent = samples.compactMap { entry in entry.1.motion.map { (entry.0, $0) } }.max { $0.1 < $1.1 }
        var winner = recent.flatMap { $0.1 > local + 0.012 ? $0.0 : nil }
        // The local and remote cursors can move together over a controlling
        // Screen Sharing canvas. Only consider that canvas at the local cursor.
        let hosts = Set(targets.flatMap { target -> [String] in
            let name = target.name.lowercased()
            return [name, name.hasSuffix(".local") ? String(name.dropLast(6)) : name + ".local"]
        })
        if local >= (recent?.1 ?? -.infinity) - 0.12, let host = controlledViewer(hosts),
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
