// Peer link: lets one remote follow the mouse across two Macs.
//
// The remote stays paired with one Mac (the "sender"). On every button press
// the sender asks the other Mac (the "receiver") a single question over the
// local network: "my cursor last moved N ms ago - is yours more recent?" If
// the receiver's cursor moved more recently, the receiver runs the button's
// action from its own actions.conf and the sender does nothing. Otherwise, or
// if the receiver does not answer in time, the sender runs the action locally.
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
    var timeoutMs = 120         // sender waits this long for the receiver
    var activity = "cursor"     // cursor | session | hid

    static func load() -> PeerConfig {
        let path = ProcessInfo.processInfo.environment["KOBE_WORKSTATION_PEER_CONF"]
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
            default: break
            }
        }
        return config
    }
}

let peerConfig = PeerConfig.load()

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

func peerLog(_ message: String) {
    let timestamp = ISO8601DateFormatter().string(from: Date())
    fputs("\(timestamp) peer: \(message)\n", stderr)
    fflush(stderr)
}

// MARK: - Activity ("which Mac has the mouse")

/// Polls the cursor position. While Universal Control has the pointer on the
/// other Mac, this Mac's cursor does not move, so "whose cursor moved last"
/// answers "where is the mouse".
final class PeerCursorTracker {
    static let shared = PeerCursorTracker()
    private let queue = DispatchQueue(label: "kobe-workstation.peer.cursor")
    private var timer: DispatchSourceTimer?
    private var lastLocation = CGPoint(x: -1, y: -1)
    private var lastMoved = DispatchTime.now()

    func start() {
        queue.sync {
            guard timer == nil else { return }
            lastLocation = CGEvent(source: nil)?.location ?? lastLocation
            let source = DispatchSource.makeTimerSource(queue: queue)
            source.schedule(deadline: .now(), repeating: .milliseconds(100))
            source.setEventHandler { [weak self] in
                guard let self, let location = CGEvent(source: nil)?.location else { return }
                if location != self.lastLocation {
                    self.lastLocation = location
                    self.lastMoved = DispatchTime.now()
                }
            }
            source.resume()
            timer = source
        }
    }

    var idleMs: Int {
        queue.sync {
            Int((DispatchTime.now().uptimeNanoseconds - lastMoved.uptimeNanoseconds) / 1_000_000)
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
    default: return PeerCursorTracker.shared.idleMs
    }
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

private func peerKey() -> SymmetricKey {
    SymmetricKey(data: Data(peerConfig.secret.utf8))
}

func peerEncode(type: String, nonce: String = UUID().uuidString, body: String) -> (text: String, nonce: String) {
    let timestamp = Int64(Date().timeIntervalSince1970 * 1000)
    let signed = "ER1 \(type) \(timestamp) \(nonce) \(body)"
    let mac = HMAC<SHA256>.authenticationCode(for: Data(signed.utf8), using: peerKey())
    let hex = mac.map { String(format: "%02x", $0) }.joined()
    return ("\(signed) \(hex)", nonce)
}

func peerDecode(_ text: String) -> PeerPacket? {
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
    guard HMAC<SHA256>.isValidAuthenticationCode(Data(macBytes), authenticating: Data(signed.utf8), using: peerKey()) else {
        return nil
    }
    let now = Int64(Date().timeIntervalSince1970 * 1000)
    guard abs(now - timestamp) < 30_000 else { return nil }
    return PeerPacket(type: parts[1], timestampMs: timestamp, nonce: parts[3], body: parts[4])
}

// MARK: - Sender

final class PeerSender {
    static let shared = PeerSender()
    private var socketFD: Int32 = -1
    private var downUntil = Date.distantPast
    private var heldOnPeer = Set<String>()
    // Presses arrive from the HID run loop and from double-click timers.
    private let lock = NSLock()

    private func openSocket() -> Bool {
        if socketFD >= 0 { return true }
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_DGRAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(peerConfig.peerHost, String(peerPort), &hints, &result) == 0, let first = result else {
            return false
        }
        defer { freeaddrinfo(result) }
        var candidate: UnsafeMutablePointer<addrinfo>? = first
        while let info = candidate {
            let fd = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            if fd >= 0 {
                if connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen) == 0 {
                    var timeout = timeval(tv_sec: peerConfig.timeoutMs / 1000,
                                          tv_usec: Int32((peerConfig.timeoutMs % 1000) * 1000))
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
    func request(type: String, body: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard !peerConfig.secret.isEmpty, !peerConfig.peerHost.isEmpty else { return nil }
        guard Date() >= downUntil else { return nil }
        guard openSocket() else {
            downUntil = Date().addingTimeInterval(10)
            return nil
        }
        let (text, nonce) = peerEncode(type: type, body: body)
        let sent = text.withCString { send(socketFD, $0, strlen($0), 0) }
        guard sent > 0 else {
            closeSocket()
            downUntil = Date().addingTimeInterval(10)
            return nil
        }
        var buffer = [UInt8](repeating: 0, count: 1024)
        // A stale reply to an earlier, timed-out request may arrive first.
        for _ in 0..<4 {
            let count = recv(socketFD, &buffer, buffer.count, 0)
            guard count > 0 else { break }
            guard let reply = peerDecode(String(decoding: buffer[0..<count], as: UTF8.self)),
                  reply.type == "ack", reply.body.hasPrefix("\(nonce):") else { continue }
            return String(reply.body.dropFirst(nonce.count + 1))
        }
        // No answer: the peer is asleep, off, or off this network. Skip it for
        // a while so local presses do not pay the timeout every time.
        closeSocket()
        downUntil = Date().addingTimeInterval(10)
        return nil
    }

    /// Returns true when the peer ran the action and the caller must not.
    func forward(button: String, phase: String) -> Bool {
        guard peerConfig.role == "sender" else { return false }
        if phase == "up" {
            lock.lock()
            let wasHeld = heldOnPeer.remove(button) != nil
            lock.unlock()
            guard wasHeld else { return false }
            _ = request(type: "evt", body: "\(button):up:0")
            return true
        }
        let reply = request(type: "evt", body: "\(button):\(phase):\(peerLocalIdleMs())")
        guard reply == "executed" else { return false }
        if phase == "down" {
            lock.lock()
            heldOnPeer.insert(button)
            lock.unlock()
        }
        return true
    }
}

/// Call first in the action path. True means the other Mac handled it.
func peerForward(button: String, phase: String = "tap") -> Bool {
    PeerSender.shared.forward(button: button, phase: phase)
}

// MARK: - Receiver

final class PeerReceiver {
    private let execute: (_ button: String, _ phase: String) -> Void
    private var seenNonces: [String] = []
    private var heldHere = Set<String>()

    init(execute: @escaping (_ button: String, _ phase: String) -> Void) {
        self.execute = execute
    }

    func start() -> Bool {
        let fd = socket(AF_INET6, SOCK_DGRAM, 0)
        guard fd >= 0 else { return false }
        var off: Int32 = 0
        var on: Int32 = 1
        setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &off, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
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
        var buffer = [UInt8](repeating: 0, count: 1024)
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
            guard !seenNonces.contains(packet.nonce) else { continue }
            seenNonces.append(packet.nonce)
            if seenNonces.count > 512 { seenNonces.removeFirst(256) }

            guard let answer = handle(packet) else { continue }
            let reply = peerEncode(type: "ack", body: "\(packet.nonce):\(answer)").text
            _ = withUnsafePointer(to: &from) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { destination in
                    reply.withCString { sendto(fd, $0, strlen($0), 0, destination, fromLength) }
                }
            }
        }
    }

    private func handle(_ packet: PeerPacket) -> String? {
        switch packet.type {
        case "ping":
            return "idle=\(peerLocalIdleMs())"
        case "stat":
            peerStatusReceived?(packet.body)
            return peerStatusProvider?() ?? "-"
        case "evt":
            let fields = packet.body.split(separator: ":").map(String.init)
            guard fields.count == 3, let senderIdleMs = Int(fields[2]) else { return nil }
            let button = fields[0]
            let phase = fields[1]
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

private var peerReceiver: PeerReceiver?

/// Starts whatever this Mac's role needs. Safe to call when role is off.
func peerLinkStart(execute: @escaping (_ button: String, _ phase: String) -> Void) {
    guard peerConfig.role == "sender" || peerConfig.role == "receiver" else { return }
    guard !peerConfig.secret.isEmpty else {
        peerLog("role=\(peerConfig.role) but no secret in peer.conf; peer link disabled")
        return
    }
    PeerCursorTracker.shared.start()
    if peerConfig.role == "receiver" {
        let receiver = PeerReceiver(execute: execute)
        if receiver.start() {
            peerReceiver = receiver
            peerLog("receiver listening on UDP \(peerPort), activity=\(peerConfig.activity)")
        } else {
            peerLog("receiver failed to bind UDP \(peerPort): \(String(cString: strerror(errno)))")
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
    let reply = PeerSender.shared.request(type: "evt", body: "\(button):\(phase):\(idleMs)")
    print(reply ?? "no answer")
    exit(reply == nil ? 1 : 0)
}

// MARK: - Probe (WorkstationPeer probe)

/// Prints the three activity signals once a second, and on a sender also the
/// peer's answer and which Mac a press would go to right now. Use it to check
/// that the chosen signal really goes quiet while the mouse is on the other Mac.
func peerProbeLoop() -> Never {
    PeerCursorTracker.shared.start()
    print("role=\(peerConfig.role) activity=\(peerConfig.activity)  (Ctrl-C to stop)")
    while true {
        sleep(1)
        var line = "cursor=\(PeerCursorTracker.shared.idleMs)ms session=\(peerInputIdleMs(.combinedSessionState))ms hid=\(peerInputIdleMs(.hidSystemState))ms"
        if peerConfig.role == "sender" {
            let local = peerLocalIdleMs()
            if let reply = PeerSender.shared.request(type: "ping", body: "-"),
               reply.hasPrefix("idle="), let remote = Int(reply.dropFirst(5)) {
                line += " | peer=\(remote)ms -> target=\(remote < local ? "PEER" : "local")"
            } else {
                line += " | peer=no answer -> target=local"
            }
        }
        print(line)
        fflush(stdout)
    }
}
