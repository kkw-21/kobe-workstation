// Peer link: lets one remote follow the mouse across two Macs.
//
// The remote stays paired with one Mac (the "sender"). Every button press goes
// to exactly one Mac, and the sender alone decides which, in two steps:
//
//   1. Ask. The sender asks the other Mac (the "receiver") how long ago its
//      cursor last moved. Asking runs nothing. No answer in time, or the
//      sender's own cursor moved more recently: the sender runs the action
//      itself and the receiver is never told about the press.
//   2. Hand over. Otherwise the sender tells the receiver to run the button's
//      action from its own actions.conf. From this point the sender never
//      runs the press itself, whatever happens to the confirmation. The order
//      is repeated a few times under one id, and the receiver runs an id once.
//
// So a slow or lost packet can at worst drop a press; it can never make both
// Macs run it.
//
// Only button names cross the network, never commands, and every packet is
// authenticated with a shared secret (HMAC-SHA256) plus a timestamp and nonce.
//
// This file has no top-level code and no dependency on any one bridge, so
// every input bridge in this repo compiles it in unchanged.

import ApplicationServices
import CryptoKit
import Darwin
import Dispatch
import Foundation

// MARK: - Configuration (~/.config/kobe-workstation/peer.conf)

struct PeerConfig {
    var role = "off"            // off | sender | receiver
    var peerHost = ""           // sender only, e.g. Other-Mac.local
    var port: UInt16 = 47811
    var secret = ""
    var timeoutMs = 250         // sender waits this long for the receiver
    var activity = "cursor"     // cursor | session | hid
    var boardURL = "http://127.0.0.1:4317"   // sender only: the TRMNL board, see menu/desk.swift

    var accessoriesOnly = false

    static func load(path specified: String? = nil) -> PeerConfig {
        let path = specified ?? ProcessInfo.processInfo.environment["KOBE_WORKSTATION_PEER_CONF"]
            ?? "\(NSHomeDirectory())/.config/kobe-workstation/peer.conf"
        var config = PeerConfig()
        guard let contents = try? String(contentsOfFile: path, encoding: .utf8) else {
            return config
        }
        for rawLine in contents.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.hasPrefix("#"), let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            switch key {
            case "role": config.role = value.lowercased()
            case "peer_host": config.peerHost = value
            case "port": config.port = UInt16(value) ?? config.port
            case "secret": config.secret = value
            case "timeout_ms": config.timeoutMs = Int(value) ?? config.timeoutMs
            case "activity": config.activity = value.lowercased()
            case "board_url": config.boardURL = value
            default: break
            }
        }
        return config
    }
}

var peerConfig = PeerConfig.load()

/// Each bridge talks on its own UDP port: the configured port plus its channel.
/// Set this before starting the link. 0 = VN11 remote, 1 = mouse buttons.
nonisolated(unsafe) var peerChannel: UInt16 = 0

var peerPort: UInt16 { peerConfig.port + peerChannel }

/// Status exchange between the two menu-bar apps (channel 2). The sender's
/// menu sends a "stat" packet carrying its own status; the receiver's menu
/// hands that to `peerStatusReceived` and answers with `peerStatusProvider`.
/// Both are called on the receiver thread. Status text never contains a space.
nonisolated(unsafe) var peerStatusProvider: (() -> String)?
nonisolated(unsafe) var peerStatusReceived: ((String) -> Void)?

/// Answers a "desk" request with this Mac's displays and desktops (see
/// menu/desk.swift). A bridge that sets no provider does not answer.
nonisolated(unsafe) var peerDesktopAction: ((String) -> String)?
nonisolated(unsafe) var peerDictationProvider: ((String) -> String)?
nonisolated(unsafe) var peerNotchProvider: ((Data) -> Data?)?
nonisolated(unsafe) var peerDeskProvider: (() -> String)?

/// Largest packet read. A desk answer is a few kilobytes; everything else is
/// far smaller.
let peerMaxPacket = 16384

func peerLog(_ message: String) {
    let timestamp = ISO8601DateFormatter().string(from: Date())
    fputs("\(timestamp) peer: \(message)\n", stderr)
    fflush(stderr)
}

// MARK: - The pointer ("which Mac has the mouse, and which screen")

/// Where the pointer is.
enum PeerPlace: Equatable {
    case here(display: UInt32)
    /// On the other Mac. An older receiver does not say which display, or
    /// whether it is that Mac's own screen.
    case there(display: UInt32?, builtin: Bool?)

    var isHere: Bool {
        if case .here = self { return true }
        return false
    }
}

/// The rule behind every answer to "which Mac has the pointer": the one whose
/// pointer moved last. While Universal Control has the pointer on the other
/// Mac, this Mac's pointer stands still.
func peerPointerIsThere(localIdleMs: Int, peerIdleMs: Int) -> Bool {
    peerIdleMs < localIdleMs
}

/// The one place in a process that knows where the pointer is. Sending a
/// press to the right Mac, the pulse for the screen the pointer arrives on and
/// the answers given to the other Mac all read it, so they cannot disagree.
///
/// This Mac's pointer is watched directly. The other Mac is learned by asking
/// it, at two moments, with the same rule: when a button is pressed (a press
/// must go to the right Mac now), and, where someone wants to follow the
/// pointer over there, when this Mac's pointer comes to rest.
final class PeerPointer {
    static let shared = PeerPointer()
    private let queue = DispatchQueue(label: "kobe-workstation.peer.pointer")
    private let askQueue = DispatchQueue(label: "kobe-workstation.peer.pointer.ask")
    private var timer: DispatchSourceTimer?
    private var lastLocation = CGPoint(x: -1, y: -1)
    private var lastMoved = DispatchTime.now()
    private var moves = 0             // counts movements, to spot a stale answer
    private var asked = true          // nothing to ask until the pointer has moved
    private var asking = false
    private var ticks = 0
    private var hereDisplay: UInt32 = 0
    private var place = PeerPlace.here(display: 0)

    private var followsPeer: () -> Bool = { false }
    private var onChange: ((_ from: PeerPlace, _ to: PeerPlace) -> Void)?

    /// For whoever wants to be told where the pointer goes. `followsPeer`
    /// (sender only, read on every tick) says whether to keep following the
    /// pointer while it is on the other Mac; without it the other Mac is only
    /// asked when a button is pressed. `onChange` is called on the pointer's
    /// own queue and must not call back into this object.
    func observe(followsPeer: @escaping () -> Bool, onChange: @escaping (_ from: PeerPlace, _ to: PeerPlace) -> Void) {
        queue.sync {
            self.followsPeer = followsPeer
            self.onChange = onChange
        }
    }

    func start() {
        queue.sync {
            guard timer == nil else { return }
            if let location = CGEvent(source: nil)?.location {
                lastLocation = location
                hereDisplay = displayAt(location)
                place = .here(display: hereDisplay)
            }
            let source = DispatchSource.makeTimerSource(queue: queue)
            source.schedule(deadline: .now(), repeating: .milliseconds(40), leeway: .milliseconds(10))
            source.setEventHandler { [weak self] in self?.tick() }
            source.resume()
            timer = source
        }
    }

    /// How long ago the person last moved this Mac's pointer.
    var movementIdleMs: Int? { queue.sync { moves > 0 ? msSince(lastMoved) : nil } }
    var idleMs: Int { queue.sync { msSince(lastMoved) } }
    /// The display this Mac's pointer is on.
    var display: UInt32 { queue.sync { hereDisplay } }
    var current: PeerPlace { queue.sync { place } }

    /// Sender, when a button is pressed: asks the other Mac now and returns
    /// true when the pointer is there. No answer in time means here. Asking
    /// runs nothing on the other Mac.
    func pressBelongsToPeer() -> Bool {
        let localIdleMs = peerLocalIdleMs()
        guard let answer = ask() else { return false }
        let there = peerPointerIsThere(localIdleMs: localIdleMs, peerIdleMs: answer.idleMs)
        queue.async { [self] in
            if there {
                set(.there(display: answer.display.flatMap { $0 == 0 ? nil : $0 }, builtin: answer.builtin))
            } else if !place.isHere {
                set(.here(display: hereDisplay))
            }
        }
        return there
    }

    private func ask() -> (idleMs: Int, display: UInt32?, builtin: Bool?)? {
        PeerSender.shared.request(type: "ping", body: "display").flatMap(peerParsePointer)
    }

    private func msSince(_ time: DispatchTime) -> Int {
        Int((DispatchTime.now().uptimeNanoseconds - time.uptimeNanoseconds) / 1_000_000)
    }

    private func displayAt(_ point: CGPoint) -> UInt32 {
        var id: CGDirectDisplayID = 0
        var count: UInt32 = 0
        CGGetDisplaysWithPoint(point, 1, &id, &count)
        return count > 0 ? id : hereDisplay
    }

    private func set(_ new: PeerPlace) {
        guard new != place else { return }
        let old = place
        place = new
        onChange?(old, new)
    }

    private func tick() {
        guard let location = CGEvent(source: nil)?.location else { return }
        if location != lastLocation {
            lastLocation = location
            lastMoved = .now()
            moves += 1
            asked = false
            hereDisplay = displayAt(location)
            set(.here(display: hereDisplay))
            return
        }
        guard peerConfig.role == "sender", followsPeer() else { return }
        if !place.isHere {
            // A few times a second: which of its displays is the pointer on?
            ticks += 1
            guard ticks % 3 == 0, !asking else { return }
            asking = true
            askQueue.async { [self] in
                let answer = ask()
                queue.async { [self] in
                    asking = false
                    guard !place.isHere, let answer, let display = answer.display, display != 0 else { return }
                    set(.there(display: display, builtin: answer.builtin))
                }
            }
            return
        }
        // This Mac's pointer has just come to rest: has it gone to the other
        // Mac? Asked once per rest, and only believed while that pointer is
        // moving right now.
        guard !asked, msSince(lastMoved) >= 120 else { return }
        asked = true
        let movesWhenAsked = moves
        askQueue.async { [self] in
            guard let answer = ask(), answer.idleMs < 400 else { return }
            queue.async { [self] in
                // Not if the pointer has moved here since asking, or if the
                // other Mac's pointer stopped before this one did: that is the
                // pointer having just come back, not having left.
                guard moves == movesWhenAsked, place.isHere,
                      peerPointerIsThere(localIdleMs: msSince(lastMoved), peerIdleMs: answer.idleMs) else { return }
                set(.there(display: answer.display.flatMap { $0 == 0 ? nil : $0 }, builtin: answer.builtin))
            }
        }
    }
}

private let peerInputEventTypes: [CGEventType] = [
    .mouseMoved, .leftMouseDown, .rightMouseDown, .leftMouseDragged, .scrollWheel, .keyDown, .flagsChanged,
]

func peerInputIdleMs(_ state: CGEventSourceStateID) -> Int {
    let seconds = peerInputEventTypes
        .map { CGEventSource.secondsSinceLastEventType(state, eventType: $0) }
        .min() ?? 0
    return Int(seconds * 1000)
}

func peerLocalIdleMs() -> Int {
    switch peerConfig.activity {
    case "session": return peerInputIdleMs(.combinedSessionState)
    case "hid": return peerInputIdleMs(.hidSystemState)
    default: return PeerPointer.shared.idleMs
    }
}

/// Reads "idle=<ms>", optionally followed by ",display=<id>" and
/// ",builtin=<0|1>" (whether that display is the Mac's own screen), from a
/// ping reply. An older receiver leaves the later fields out.
func peerParsePointer(_ reply: String) -> (idleMs: Int, display: UInt32?, builtin: Bool?)? {
    var idleMs: Int?
    var display: UInt32?
    var builtin: Bool?
    for field in reply.split(separator: ",") {
        if field.hasPrefix("idle=") { idleMs = Int(field.dropFirst(5)) }
        if field.hasPrefix("display=") { display = UInt32(field.dropFirst(8)) }
        if field.hasPrefix("builtin=") { builtin = field.dropFirst(8) == "1" }
    }
    guard let idleMs else { return nil }
    return (idleMs, display, builtin)
}

// MARK: - Wire format
//
//   ER1 <type> <unix_ms> <nonce> <body> <hmac_hex>
//
// Fields are space separated; body never contains a space.

struct PeerPacket {
    let type: String
    let timestampMs: Int64
    let nonce: String
    let body: String
}

private func peerKey(_ config: PeerConfig = peerConfig) -> SymmetricKey {
    let base = SymmetricKey(data: Data(config.secret.utf8))
    guard config.accessoriesOnly else { return base }
    return HKDF<SHA256>.deriveKey(inputKeyMaterial: base, info: Data("workstation/accessory/v1/\(peerChannel)".utf8), outputByteCount: 32)
}

// Desk telemetry is authenticated. Notch requests and responses additionally need confidentiality.
private func notchKey(_ direction: String) -> SymmetricKey {
    HKDF<SHA256>.deriveKey(inputKeyMaterial:peerKey(), info:Data(("TRMNL/notch/v1/" + direction).utf8), outputByteCount:32)
}
func sealNotch(_ data: Data, direction: String) -> String? {
    guard data.count <= 5500, let sealed = try? AES.GCM.seal(data, using:notchKey(direction)) else { return nil }
    return sealed.combined?.base64EncodedString()
}
func openNotch(_ text: String, direction: String) -> Data? {
    guard text.count < 8000, let data = Data(base64Encoded:text),
          let box = try? AES.GCM.SealedBox(combined:data) else { return nil }
    return try? AES.GCM.open(box, using:notchKey(direction))
}

func peerEncode(type: String, nonce: String = UUID().uuidString, body: String, config: PeerConfig = peerConfig) -> (text: String, nonce: String) {
    let timestamp = Int64(Date().timeIntervalSince1970 * 1000)
    let signed = "ER1 \(type) \(timestamp) \(nonce) \(body)"
    let mac = HMAC<SHA256>.authenticationCode(for: Data(signed.utf8), using: peerKey(config))
    let hex = mac.map { String(format: "%02x", $0) }.joined()
    return ("\(signed) \(hex)", nonce)
}

func peerDecode(_ text: String, config: PeerConfig = peerConfig) -> PeerPacket? {
    let parts = text.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
    guard parts.count == 6, parts[0] == "ER1", let timestamp = Int64(parts[2]) else { return nil }
    let signed = parts[0..<5].joined(separator: " ")
    var macBytes: [UInt8] = []
    var index = parts[5].startIndex
    while index < parts[5].endIndex {
        guard let next = parts[5].index(index, offsetBy: 2, limitedBy: parts[5].endIndex),
              let byte = UInt8(parts[5][index..<next], radix: 16) else { return nil }
        macBytes.append(byte)
        index = next
    }
    guard HMAC<SHA256>.isValidAuthenticationCode(Data(macBytes), authenticating: Data(signed.utf8), using: peerKey(config)) else {
        return nil
    }
    let now = Int64(Date().timeIntervalSince1970 * 1000)
    guard abs(now - timestamp) < 30_000 else { return nil }
    return PeerPacket(type: parts[1], timestampMs: timestamp, nonce: parts[3], body: parts[4])
}

// MARK: - Sender

final class PeerSender {
    static let shared = PeerSender()
    let config: PeerConfig
    init(config: PeerConfig = peerConfig) { self.config = config }

    deinit { closeSocket() }

    private var socketFD: Int32 = -1
    private var downUntil = Date.distantPast
    // Unanswered requests in a row. Wi-Fi between two Macs has slow moments,
    // so one miss is not treated as the peer being gone.
    private var misses = 0
    private let missesBeforeBackoff = 3
    private var heldOnPeer = Set<String>()
    // Presses arrive from the HID run loop and from double-click timers.
    private let lock = NSLock()

    private func openSocket() -> Bool {
        if socketFD >= 0 { return true }
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_DGRAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(config.peerHost, String(Int(config.port) + Int(peerChannel)), &hints, &result) == 0, let first = result else {
            return false
        }
        defer { freeaddrinfo(result) }
        var candidate: UnsafeMutablePointer<addrinfo>? = first
        while let info = candidate {
            let fd = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            if fd >= 0 {
                if connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen) == 0 {
                    var timeout = timeval(tv_sec: config.timeoutMs / 1000,
                                          tv_usec: Int32((config.timeoutMs % 1000) * 1000))
                    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
                    socketFD = fd
                    return true
                }
                close(fd)
            }
            candidate = info.pointee.ai_next
        }
        return false
    }

    private func closeSocket() {
        if socketFD >= 0 { close(socketFD) }
        socketFD = -1
    }

    /// Sends one packet and returns the body of the authenticated reply to it.
    /// With `attempts` > 1 the identical packet (same nonce) is sent again
    /// after each timeout; the receiver acts on a nonce only once.
    func request(type: String, body: String, attempts: Int = 1) -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard !config.secret.isEmpty, !config.peerHost.isEmpty else { return nil }
        guard Date() >= downUntil else { return nil }
        guard openSocket() else {
            downUntil = Date().addingTimeInterval(10)
            return nil
        }
        let (text, nonce) = peerEncode(type: type, body: body, config: config)
        var buffer = [UInt8](repeating: 0, count: peerMaxPacket)
        for _ in 0..<max(1, attempts) {
            let sent = text.withCString { send(socketFD, $0, strlen($0), 0) }
            guard sent > 0 else { break }
            // A stale reply to an earlier, timed-out request may arrive first.
            for _ in 0..<4 {
                let count = recv(socketFD, &buffer, buffer.count, 0)
                guard count > 0 else { break }
                guard let reply = peerDecode(String(decoding: buffer[0..<count], as: UTF8.self), config: config),
                      reply.type == "ack", reply.body.hasPrefix("\(nonce):") else { continue }
                misses = 0
                return String(reply.body.dropFirst(nonce.count + 1))
            }
        }
        // No answer. A single miss is usually a slow moment on the network, so
        // the next press asks again. After several in a row the peer is taken
        // to be asleep, off, or off this network, and is skipped for a while so
        // local presses do not pay the timeout every time. One request is let
        // through after each pause, to notice the peer coming back.
        misses += 1
        if misses >= missesBeforeBackoff {
            closeSocket()   // look the host up again next time
            downUntil = Date().addingTimeInterval(10)
        }
        return nil
    }

    /// Returns true when the press belongs to the peer and the caller must
    /// not run it. False means the peer was never told to run it.
    func forward(button: String, phase: String) -> Bool {
        guard peerConfig.role == "sender" else { return false }
        if phase == "up" {
            lock.lock()
            let wasHeld = heldOnPeer.remove(button) != nil
            lock.unlock()
            guard wasHeld else { return false }
            handOver(button: button, phase: "up")
            return true
        }
        // Step 1: ask only. A ping runs nothing on the peer, so falling back
        // to this Mac after a missing answer cannot double the press.
        guard PeerPointer.shared.pressBelongsToPeer() else { return false }
        // Step 2: the press now belongs to the peer, confirmed or not.
        if phase == "down" {
            lock.lock()
            heldOnPeer.insert(button)
            lock.unlock()
        }
        handOver(button: button, phase: phase)
        return true
    }

    private func handOver(button: String, phase: String) {
        let reply = request(type: "evt", body: "\(button):\(phase):\(peerForcedIdleMs)", attempts: 3)
        if reply != "executed" {
            peerLog("\(button) \(phase) handed to the other Mac but not confirmed (\(reply ?? "no answer")); not running it here")
        }
    }
}

/// Idle time a sender puts in a hand-over: it has already decided, so the
/// receiver's own comparison must always agree.
let peerForcedIdleMs = Int(Int32.max)

/// Call first in the action path. True means the other Mac handled it.
func peerForward(button: String, phase: String = "tap") -> Bool {
    PeerSender.shared.forward(button: button, phase: phase)
}

// MARK: - Receiver

final class PeerReceiver {
    private let execute: (_ button: String, _ phase: String) -> Void
    // Answers already given, by nonce. A repeated packet gets the same answer
    // again and is never acted on twice.
    private var seenNonces: [String] = []
    private var answers: [String: String] = [:]
    private var heldHere = Set<String>()

    init(execute: @escaping (_ button: String, _ phase: String) -> Void) {
        self.execute = execute
    }

    func start() -> Bool {
        let fd = socket(AF_INET6, SOCK_DGRAM, 0)
        guard fd >= 0 else { return false }
        var off: Int32 = 0
        setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &off, socklen_t(MemoryLayout<Int32>.size))
        // No SO_REUSEADDR: the port must have exactly one listener. With it, a
        // leftover older copy of a bridge kept answering alongside the new one.
        var address = sockaddr_in6()
        address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        address.sin6_family = sa_family_t(AF_INET6)
        address.sin6_port = peerPort.bigEndian
        address.sin6_addr = in6addr_any
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
        guard bound == 0 else {
            close(fd)
            return false
        }
        Thread.detachNewThread { [self] in loop(fd) }
        return true
    }

    private func loop(_ fd: Int32) {
        var buffer = [UInt8](repeating: 0, count: peerMaxPacket)
        while true {
            var from = sockaddr_storage()
            var fromLength = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let count = withUnsafeMutablePointer(to: &from) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    recvfrom(fd, &buffer, buffer.count, 0, $0, &fromLength)
                }
            }
            guard count > 0 else { continue }
            guard let packet = peerDecode(String(decoding: buffer[0..<count], as: UTF8.self)) else {
                continue
            }
            let answer: String
            if let earlier = answers[packet.nonce] {
                answer = earlier
            } else {
                guard !seenNonces.contains(packet.nonce) else { continue }
                seenNonces.append(packet.nonce)
                if seenNonces.count > 512 {
                    seenNonces[..<256].forEach { answers[$0] = nil }
                    seenNonces.removeFirst(256)
                }
                guard let fresh = handle(packet) else { continue }
                answers[packet.nonce] = fresh
                answer = fresh
            }
            let reply = peerEncode(type: "ack", body: "\(packet.nonce):\(answer)").text
            _ = withUnsafePointer(to: &from) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { destination in
                    reply.withCString { sendto(fd, $0, strlen($0), 0, destination, fromLength) }
                }
            }
        }
    }

    private func handle(_ packet: PeerPacket) -> String? {
        if packet.type == "dictation" {
            guard peerConfig.role == "receiver", peerConfig.accessoriesOnly, peerChannel == 0 else { return nil }
            return peerDictationProvider?(packet.body)
        }
        if peerConfig.accessoriesOnly && !["ping", "evt"].contains(packet.type) { return nil }
        switch packet.type {
        case "ping":
            // Body "display" also asks which display the pointer is on. An
            // answer never contains a space, so the two are joined by a comma.
            if packet.body == "ready", peerConfig.accessoriesOnly {
                return CGPreflightPostEventAccess() ? "ready" : "needs-accessibility"
            }
            if packet.body == "motion" {
                return PeerPointer.shared.movementIdleMs.map { "idle=\($0)" } ?? "waiting"
            }
            if packet.body == "display" {
                let display = PeerPointer.shared.display
                return "idle=\(peerLocalIdleMs()),display=\(display),builtin=\(CGDisplayIsBuiltin(display) != 0 ? 1 : 0)"
            }
            return "idle=\(peerLocalIdleMs())"
        case "stat":
            peerStatusReceived?(packet.body)
            return peerStatusProvider?() ?? "-"
        case "desktop-action":
            return peerDesktopAction?(packet.body)
        case "notch":
            guard peerConfig.role == "receiver", let data = openNotch(packet.body, direction:"request"),
                  let response = peerNotchProvider?(data) else { return nil }
            return sealNotch(response, direction:"response")
        case "desk":
            return peerDeskProvider?()
        case "evt":
            let fields = packet.body.split(separator: ":").map(String.init)
            guard fields.count == 3, let senderIdleMs = Int(fields[2]) else { return nil }
            let button = fields[0]
            let phase = fields[1]
            if peerConfig.accessoriesOnly {
                guard phase == "tap", accessoryButtonAllowed(button, channel: peerChannel) else { return "declined" }
                guard CGPreflightPostEventAccess() else { return "needs-accessibility" }
            }
            if phase == "up" {
                guard heldHere.remove(button) != nil else { return "declined" }
            } else {
                let localIdleMs = peerLocalIdleMs()
                guard localIdleMs < senderIdleMs else {
                    peerLog("declined \(button) (mouse is on the other Mac: here idle \(localIdleMs)ms, there \(senderIdleMs)ms)")
                    return "declined"
                }
                if phase == "down" { heldHere.insert(button) }
            }
            peerLog("executing \(button) \(phase)")
            DispatchQueue.main.async { self.execute(button, phase) }
            return "executed"
        default:
            return nil
        }
    }
}

// Keep the accessory-only listener confined to the physical controls we divert.
func accessoryButtonAllowed(_ name: String, channel: UInt16) -> Bool {
    if channel == 0 {
        return ["ok", "center_tap", "left", "right", "right_double", "up", "up_double",
                "down", "down_double", "function", "function_double", "shutter", "zoom_in", "zoom_out"].contains(name)
    }
    guard channel == 1 else { return false }
    let buttons = ["back", "forward", "gesture", "middle", "mode_shift", "haptic"]
    if buttons.contains(name) { return true }
    return buttons.contains { button in ["tap", "left", "right", "up", "down"].contains { name == button + "_" + $0 } }
}

private var peerReceiver: PeerReceiver?

/// Starts whatever this Mac's role needs. Safe to call when role is off.
func peerLinkStart(execute: @escaping (_ button: String, _ phase: String) -> Void) {
    guard peerConfig.role == "sender" || peerConfig.role == "receiver" else { return }
    guard !peerConfig.secret.isEmpty else {
        peerLog("role=\(peerConfig.role) but no secret in peer.conf; peer link disabled")
        return
    }
    PeerPointer.shared.start()
    if peerConfig.role == "receiver" {
        let receiver = PeerReceiver(execute: execute)
        peerReceiver = receiver
        if receiver.start() {
            peerLog("receiver listening on UDP \(peerPort), activity=\(peerConfig.activity)")
        } else {
            // Usually the previous copy of this bridge, still shutting down.
            peerLog("UDP \(peerPort) is in use (\(String(cString: strerror(errno)))): waiting for the other process to let go")
            Thread.detachNewThread {
                while !receiver.start() { sleep(1) }
                peerLog("receiver listening on UDP \(peerPort), activity=\(peerConfig.activity)")
            }
        }
    } else {
        peerLog("sender forwarding to \(peerConfig.peerHost):\(peerPort), activity=\(peerConfig.activity)")
    }
}

// MARK: - Manual send (WorkstationPeer send <button> [phase] [idle_ms])

/// Sends one button to the peer without the remote, to test the link. Pass a
/// large idle_ms to make the peer accept regardless of where the mouse is.
func peerSendOnce(_ arguments: [String]) -> Never {
    guard peerConfig.role == "sender", let button = arguments.first else {
        print("usage: WorkstationPeer send <button> [tap|down|up] [idle_ms]   (needs role = sender in peer.conf)")
        exit(64)
    }
    let phase = arguments.count > 1 ? arguments[1] : "tap"
    let idleMs = arguments.count > 2 ? (Int(arguments[2]) ?? 0) : 0
    let reply = PeerSender.shared.request(type: "evt", body: "\(button):\(phase):\(idleMs)", attempts: 3)
    print(reply ?? "no answer")
    exit(reply == nil ? 1 : 0)
}

// MARK: - Probe (WorkstationPeer probe)

/// Prints the three activity signals once a second, and on a sender also the
/// peer's answer and which Mac a press would go to right now. Use it to check
/// that the chosen signal really goes quiet while the mouse is on the other Mac.
func peerProbeLoop() -> Never {
    PeerPointer.shared.start()
    print("role=\(peerConfig.role) activity=\(peerConfig.activity)  (Ctrl-C to stop)")
    while true {
        sleep(1)
        var line = "cursor=\(PeerPointer.shared.idleMs)ms session=\(peerInputIdleMs(.combinedSessionState))ms hid=\(peerInputIdleMs(.hidSystemState))ms"
        if peerConfig.role == "sender" {
            let local = peerLocalIdleMs()
            if let reply = PeerSender.shared.request(type: "ping", body: "-"),
               reply.hasPrefix("idle="), let remote = Int(reply.dropFirst(5)) {
                line += " | peer=\(remote)ms -> target=\(peerPointerIsThere(localIdleMs: local, peerIdleMs: remote) ? "PEER" : "local")"
            } else {
                line += " | peer=no answer -> target=local"
            }
        }
        print(line)
        fflush(stdout)
    }
}
