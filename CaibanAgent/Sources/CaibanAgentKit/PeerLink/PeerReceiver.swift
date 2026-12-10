// Peer link, receiving side. Moved from PeerReceiver in shared/peer_link.swift.
//
// Two changes from the old bridges:
//   - Where it listens. The old receiver bound every interface (in6addr_any). This one binds the
//     address it is given: loopback when none is configured, or one interface address such as
//     this Mac's private-network (Tailscale) address. "any" restores the old behaviour.
//   - How it waits. A kernel read event per socket on a serial queue, instead of a thread parked
//     in recvfrom per process.

import ApplicationServices
import Darwin
import Foundation

public enum PeerBind: Equatable {
    case loopback
    case any
    case address(String)

    public static func parse(_ text: String?) -> PeerBind {
        guard let text = text?.trimmingCharacters(in: .whitespaces), !text.isEmpty else { return .loopback }
        switch text.lowercased() {
        case "loopback", "localhost", "127.0.0.1", "::1": return .loopback
        case "any", "*", "0.0.0.0", "::": return .any
        default: return .address(text)
        }
    }

    public var description: String {
        switch self {
        case .loopback: return "loopback"
        case .any: return "every interface"
        case .address(let address): return address
        }
    }

    /// Bound UDP sockets for this choice, or nil when the address cannot be bound (not an
    /// address of this Mac, the interface is not up yet, or the port is taken).
    func sockets(port: UInt16) -> [Int32]? {
        // No SO_REUSEADDR: the port must have exactly one listener. With it, a
        // leftover older copy of a bridge kept answering alongside the new one.
        switch self {
        case .any:
            let fd = socket(AF_INET6, SOCK_DGRAM, 0)
            guard fd >= 0 else { return nil }
            var off: Int32 = 0
            setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &off, socklen_t(MemoryLayout<Int32>.size))
            var address = sockaddr_in6()
            address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            address.sin6_family = sa_family_t(AF_INET6)
            address.sin6_port = port.bigEndian
            address.sin6_addr = in6addr_any
            let bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
            }
            guard bound == 0 else { close(fd); return nil }
            return [fd]
        case .loopback:
            // Both loopback families: "localhost" may resolve to either.
            var fds: [Int32] = []
            for literal in ["127.0.0.1", "::1"] {
                if let fd = PeerBind.bindLiteral(literal, port: port) { fds.append(fd) }
            }
            guard fds.count == 2 else { fds.forEach { close($0) }; return nil }
            return fds
        case .address(let literal):
            return PeerBind.bindLiteral(literal, port: port).map { [$0] }
        }
    }

    private static func bindLiteral(_ literal: String, port: UInt16) -> Int32? {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_DGRAM
        hints.ai_flags = AI_NUMERICHOST | AI_NUMERICSERV | AI_PASSIVE
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(literal, String(port), &hints, &result) == 0, let info = result else { return nil }
        defer { freeaddrinfo(result) }
        let fd = socket(info.pointee.ai_family, SOCK_DGRAM, 0)
        guard fd >= 0 else { return nil }
        if info.pointee.ai_family == AF_INET6 {
            var on: Int32 = 1
            setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &on, socklen_t(MemoryLayout<Int32>.size))
        }
        guard bind(fd, info.pointee.ai_addr, info.pointee.ai_addrlen) == 0 else { close(fd); return nil }
        return fd
    }
}

/// What a channel does with the packets it accepts. A channel that leaves a handler out does
/// not answer that packet type.
public struct PeerHandlers {
    /// "evt": run this button here. Called on the receiver's queue; must hand the work on.
    public var execute: (_ button: String, _ phase: String) -> Void = { _, _ in }
    public var statusProvider: (() -> String)?
    public var statusReceived: ((String) -> Void)?
    public var desktopAction: ((String) -> String)?
    public var notch: ((Data) -> Data?)?
    public var desk: (() -> String)?
    public init() {}
}

public final class PeerReceiver {
    public let config: PeerConfig
    public let channel: UInt16
    public let bind: PeerBind
    private let handlers: PeerHandlers
    private let queue: DispatchQueue
    private var sources: [DispatchSourceRead] = []
    // Answers already given, by nonce. A repeated packet gets the same answer
    // again and is never acted on twice.
    private var seenNonces: [String] = []
    private var answers: [String: String] = [:]
    private var heldHere = Set<String>()

    public var port: UInt16 { config.port + channel }

    public init(config: PeerConfig, channel: UInt16, bind: PeerBind, handlers: PeerHandlers) {
        self.config = config
        self.channel = channel
        self.bind = bind
        self.handlers = handlers
        queue = DispatchQueue(label: "caiban.peer.receiver.\(channel)")
    }

    /// False when the address or port cannot be bound right now.
    public func start() -> Bool {
        guard let fds = bind.sockets(port: port) else { return false }
        queue.sync {
            for fd in fds {
                _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
                let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
                source.setEventHandler { [weak self] in self?.drain(fd) }
                source.setCancelHandler { close(fd) }
                source.resume()
                sources.append(source)
            }
        }
        return true
    }

    public func stop() {
        queue.sync {
            sources.forEach { $0.cancel() }
            sources = []
        }
    }

    private func drain(_ fd: Int32) {
        var buffer = [UInt8](repeating: 0, count: peerMaxPacket)
        while true {
            var from = sockaddr_storage()
            var fromLength = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let count = withUnsafeMutablePointer(to: &from) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    recvfrom(fd, &buffer, buffer.count, 0, $0, &fromLength)
                }
            }
            guard count > 0 else { return }
            guard let packet = PeerWire.decode(String(decoding: buffer[0..<count], as: UTF8.self), config: config, channel: channel) else {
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
            let reply = PeerWire.encode(type: "ack", body: "\(packet.nonce):\(answer)", config: config, channel: channel).text
            _ = withUnsafePointer(to: &from) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { destination in
                    reply.withCString { sendto(fd, $0, strlen($0), 0, destination, fromLength) }
                }
            }
        }
    }

    func handle(_ packet: PeerPacket) -> String? {
        if config.accessoriesOnly && !["ping", "evt"].contains(packet.type) { return nil }
        switch packet.type {
        case "ping":
            // Body "display" also asks which display the pointer is on. An
            // answer never contains a space, so the two are joined by a comma.
            if packet.body == "ready", config.accessoriesOnly {
                return CGPreflightPostEventAccess() ? "ready" : "needs-accessibility"
            }
            if packet.body == "motion" {
                return PointerSampler.shared.movementIdleMs.map { "idle=\($0)" } ?? "waiting"
            }
            if packet.body == "display" {
                let display = PointerSampler.shared.display
                return "idle=\(InputActivity.localIdleMs(config.activity)),display=\(display),builtin=\(CGDisplayIsBuiltin(display) != 0 ? 1 : 0)"
            }
            return "idle=\(InputActivity.localIdleMs(config.activity))"
        case "stat":
            handlers.statusReceived?(packet.body)
            return handlers.statusProvider?() ?? "-"
        case "desktop-action":
            return handlers.desktopAction?(packet.body)
        case "notch":
            guard config.role == "receiver", let provider = handlers.notch,
                  let data = PeerWire.openNotch(packet.body, direction: "request", config: config, channel: channel),
                  let response = provider(data) else { return nil }
            return PeerWire.sealNotch(response, direction: "response", config: config, channel: channel)
        case "desk":
            return handlers.desk?()
        case "evt":
            let fields = packet.body.split(separator: ":").map(String.init)
            guard fields.count == 3, let senderIdleMs = Int(fields[2]) else { return nil }
            let button = fields[0]
            let phase = fields[1]
            if config.accessoriesOnly {
                guard phase == "tap", accessoryButtonAllowed(button, channel: channel) else { return "declined" }
                guard CGPreflightPostEventAccess() else { return "needs-accessibility" }
            }
            if phase == "up" {
                guard heldHere.remove(button) != nil else { return "declined" }
            } else {
                let localIdleMs = InputActivity.localIdleMs(config.activity)
                guard localIdleMs < senderIdleMs else {
                    peerLog("declined \(button) (mouse is on the other Mac: here idle \(localIdleMs)ms, there \(senderIdleMs)ms)")
                    return "declined"
                }
                if phase == "down" { heldHere.insert(button) }
            }
            peerLog("executing \(button) \(phase)")
            handlers.execute(button, phase)
            return "executed"
        default:
            return nil
        }
    }
}
