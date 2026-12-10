// Peer link, sending side. Moved from PeerSender in shared/peer_link.swift.
//
// The device stays with one Mac (the "sender"). Every button press goes to exactly one Mac, and
// the sender alone decides which, in two steps:
//   1. Ask. The sender asks the other Mac how long ago its cursor last moved. Asking runs
//      nothing. No answer in time, or the sender's own cursor moved more recently: the sender
//      runs the action itself and the receiver is never told about the press.
//   2. Hand over. Otherwise the sender tells the receiver to run the button's action from its
//      own config. From this point the sender never runs the press itself, whatever happens to
//      the confirmation. The order is repeated a few times under one id, and the receiver runs
//      an id once.
// So a slow or lost packet can at worst drop a press; it can never make both Macs run it.

import Darwin
import Foundation

public final class PeerSender {
    public let config: PeerConfig
    public let channel: UInt16
    public init(config: PeerConfig, channel: UInt16) {
        self.config = config
        self.channel = channel
    }

    deinit { closeSocket() }

    private var socketFD: Int32 = -1
    private var downUntil = Date.distantPast
    // Unanswered requests in a row. Wi-Fi between two Macs has slow moments,
    // so one miss is not treated as the peer being gone.
    private var misses = 0
    private let missesBeforeBackoff = 3
    private var heldOnPeer = Set<String>()
    // Presses arrive from the HID threads and from double-click timers.
    private let lock = NSLock()

    private func openSocket() -> Bool {
        if socketFD >= 0 { return true }
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_DGRAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(config.peerHost, String(Int(config.port) + Int(channel)), &hints, &result) == 0, let first = result else {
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
    public func request(type: String, body: String, attempts: Int = 1) -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard !config.secret.isEmpty, !config.peerHost.isEmpty else { return nil }
        guard Date() >= downUntil else { return nil }
        guard openSocket() else {
            downUntil = Date().addingTimeInterval(10)
            return nil
        }
        let (text, nonce) = PeerWire.encode(type: type, body: body, config: config, channel: channel)
        var buffer = [UInt8](repeating: 0, count: peerMaxPacket)
        for _ in 0..<max(1, attempts) {
            let sent = text.withCString { send(socketFD, $0, strlen($0), 0) }
            guard sent > 0 else { break }
            // A stale reply to an earlier, timed-out request may arrive first.
            for _ in 0..<4 {
                let count = recv(socketFD, &buffer, buffer.count, 0)
                guard count > 0 else { break }
                guard let reply = PeerWire.decode(String(decoding: buffer[0..<count], as: UTF8.self), config: config, channel: channel),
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

    func askPointer() -> PointerAnswer? {
        request(type: "ping", body: "display").flatMap(peerParsePointer)
    }

    /// Returns true when the press belongs to the peer and the caller must
    /// not run it. False means the peer was never told to run it.
    public func forward(button: String, phase: String = "tap") -> Bool {
        guard config.role == "sender" else { return false }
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
        guard PointerSampler.shared.pressBelongsToPeer(localIdleMs: InputActivity.localIdleMs(config.activity), ask: askPointer) else { return false }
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
