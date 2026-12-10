// The agent's one connection to the local hub: a Unix domain socket, newline-delimited JSON.
//
//   agent -> hub   {"type":"hello","machine":…,"version":…}
//                  {"type":"event","kind":…,"ts":<ms>,"payload":{…}}
//                  {"type":"result","id":…,"ok":…,"payload":{…},"error":…}
//   hub -> agent   {"type":"command","id":…,"kind":…,"payload":{…}}
//
// The hub being down is normal. Everything here runs on the client's own queue and nothing in
// the hardware path ever waits for it: `publish` and `result` return at once. While there is no
// hub, the latest snapshot of each kind is kept (and sent right after the next hello), button
// events are dropped, and results wait briefly. Reconnecting backs off from 0.5 s to 15 s.

import Darwin
import Foundation

public final class HubClient {
    public let socketPath: String
    private let machine: String
    private let version: String
    private let queue = DispatchQueue(label: "caiban.hub")
    private var backoff: Backoff
    private var fd: Int32 = -1
    private var source: DispatchSourceRead?
    private var framer = LineFramer()
    private var generation = 0
    private var running = false
    private var sticky: [String: Data] = [:]          // "kind/slot" -> the last line published
    private var stickyOrder: [String] = []
    private var pendingResults: [(line: Data, at: Date)] = []
    private var connects = 0

    /// Called on the client's queue.
    public var onCommand: ((HubMessage.Command) -> Void)?
    public var onConnection: ((Bool) -> Void)?

    public init(socketPath: String, machine: String, version: String, backoff: Backoff = Backoff()) {
        self.socketPath = socketPath
        self.machine = machine
        self.version = version
        self.backoff = backoff
    }

    public var isConnected: Bool { queue.sync { fd >= 0 } }
    /// How many times a connection has been made (the tests and the status use it).
    public var connectionCount: Int { queue.sync { connects } }

    public func start() {
        queue.async { [self] in
            guard !running else { return }
            running = true
            connect()
        }
    }

    public func stop() {
        queue.sync {
            running = false
            generation += 1
            closeConnection()
        }
    }

    /// Sends an event. A snapshot kind (`slot` tells several of one kind apart, e.g. per machine or
    /// per device) is remembered and sent again after a reconnect; other events are sent only if
    /// the hub is there now.
    public func publish(kind: String, payload: [String: Any], slot: String = "") {
        guard let line = HubMessage.event(kind: kind, payload: payload) else { return }
        queue.async { [self] in
            if HubMessage.snapshotKinds.contains(kind) {
                let key = kind + "/" + slot
                if sticky[key] == nil { stickyOrder.append(key) }
                sticky[key] = line
            }
            if fd >= 0 { write(line) }
        }
    }

    public func result(id: String, ok: Bool, payload: [String: Any] = [:], error: String? = nil) {
        guard let line = HubMessage.result(id: id, ok: ok, payload: payload, error: error) else { return }
        queue.async { [self] in
            if fd >= 0, write(line) { return }
            pendingResults.append((line, Date()))
            if pendingResults.count > 64 { pendingResults.removeFirst(pendingResults.count - 64) }
        }
    }

    // MARK: - Connection (all on `queue`)

    private func connect() {
        guard running, fd < 0 else { return }
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { scheduleReconnect(); return }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard pathBytes.count < capacity else {
            agentLog("hub", "socket path is too long (\(pathBytes.count) bytes, limit \(capacity - 1)): \(socketPath)")
            close(descriptor)
            running = false
            return
        }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: pathBytes)
            raw[pathBytes.count] = 0
        }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard connected == 0 else {
            close(descriptor)
            scheduleReconnect()
            return
        }
        var on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
        fd = descriptor
        framer = LineFramer()
        generation += 1
        connects += 1
        backoff.reset()
        let mine = generation
        let reader = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        reader.setEventHandler { [weak self] in self?.readable(mine) }
        reader.setCancelHandler { close(descriptor) }
        source = reader
        reader.resume()
        agentLog("hub", "connected to \(socketPath)")
        // Who we are, then everything the hub missed.
        guard let hello = HubMessage.hello(machine: machine, version: version), write(hello) else { return }
        for key in stickyOrder { if let line = sticky[key], !write(line) { return } }
        let waiting = pendingResults.filter { Date().timeIntervalSince($0.at) < 60 }
        pendingResults = []
        for entry in waiting where !write(entry.line) { return }
        onConnection?(true)
    }

    private func readable(_ mine: Int) {
        guard mine == generation, fd >= 0 else { return }
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let count = read(fd, &buffer, buffer.count)
            if count > 0 {
                for line in framer.feed(Data(buffer[0..<count])) {
                    if let command = HubMessage.command(from: line) {
                        onCommand?(command)
                    } else {
                        agentLog("hub", "ignored a line that is not a command (\(line.count) bytes)")
                    }
                    guard mine == generation else { return }
                }
                if framer.overflowed { agentLog("hub", "a line exceeded \(LineFramer.maxLine) bytes"); disconnect(); return }
            } else if count == 0 {
                disconnect()      // the hub closed
                return
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                return
            } else if errno != EINTR {
                disconnect()
                return
            }
        }
    }

    /// Writes one whole line. A hub that stops reading for 2 s is dropped rather than waited for.
    @discardableResult
    private func write(_ line: Data) -> Bool {
        guard fd >= 0 else { return false }
        var offset = 0
        let failed: Bool = line.withUnsafeBytes { raw -> Bool in
            while offset < raw.count {
                let sent = send(fd, raw.baseAddress! + offset, raw.count - offset, 0)
                if sent > 0 { offset += sent; continue }
                if sent < 0, errno == EINTR { continue }
                if sent < 0, errno == EAGAIN || errno == EWOULDBLOCK {
                    var waiter = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    if poll(&waiter, 1, 2000) > 0 { continue }
                }
                return true
            }
            return false
        }
        if failed { disconnect() }
        return !failed
    }

    private func closeConnection() {
        source?.cancel()      // closes the descriptor
        source = nil
        fd = -1
    }

    private func disconnect() {
        guard fd >= 0 else { return }
        generation += 1
        closeConnection()
        agentLog("hub", "connection lost; hardware carries on without it")
        onConnection?(false)
        scheduleReconnect()
    }

    private func scheduleReconnect() {
        guard running else { return }
        let delay = backoff.next()
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.connect() }
    }
}
