import XCTest
@testable import CaibanAgentKit

/// The moved sender and receiver, talking over UDP on loopback, on a port far from the real ones.
final class PeerLoopbackTests: XCTestCase {
    private func pair(port: UInt16, accessory: Bool = false, handlers: PeerHandlers = PeerHandlers()) throws -> (PeerSender, PeerReceiver) {
        var receiverConfig = PeerConfig()
        receiverConfig.role = "receiver"; receiverConfig.port = port; receiverConfig.secret = "loopback-test"; receiverConfig.accessoriesOnly = accessory
        var senderConfig = receiverConfig
        senderConfig.role = "sender"; senderConfig.peerHost = "127.0.0.1"; senderConfig.timeoutMs = 400
        let receiver = PeerReceiver(config: receiverConfig, channel: 1, bind: .loopback, handlers: handlers)
        try XCTSkipUnless(receiver.start(), "UDP \(port + 1) on loopback is in use")
        addTeardownBlock { receiver.stop() }
        return (PeerSender(config: senderConfig, channel: 1), receiver)
    }

    func testDefaultBindIsLoopbackOnly() throws {
        let fds = try XCTUnwrap(PeerBind.loopback.sockets(port: 47_961))
        defer { fds.forEach { close($0) } }
        var families: [Int32] = []
        for fd in fds {
            var storage = sockaddr_storage()
            var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
            XCTAssertEqual(withUnsafeMutablePointer(to: &storage) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) } }, 0)
            families.append(Int32(storage.ss_family))
            if storage.ss_family == sa_family_t(AF_INET) {
                let address = withUnsafePointer(to: &storage) { $0.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee } }
                XCTAssertEqual(address.sin_addr.s_addr, UInt32(0x7f00_0001).bigEndian, "bound to 127.0.0.1, not 0.0.0.0")
                XCTAssertEqual(UInt16(bigEndian: address.sin_port), 47_961)
            } else {
                var address = withUnsafePointer(to: &storage) { $0.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee } }
                var loopback = in6addr_loopback
                XCTAssertEqual(memcmp(&address.sin6_addr, &loopback, MemoryLayout<in6_addr>.size), 0, "bound to ::1, not ::")
            }
        }
        XCTAssertEqual(Set(families), [AF_INET, AF_INET6])
        // An address this Mac does not have cannot be bound; the agent retries until it can.
        XCTAssertNil(PeerBind.address("203.0.113.9").sockets(port: 47_963))
        XCTAssertNil(PeerBind.address("not an address").sockets(port: 47_963))
        let specific = try XCTUnwrap(PeerBind.address("127.0.0.1").sockets(port: 47_965))
        XCTAssertEqual(specific.count, 1)
        specific.forEach { close($0) }
    }

    func testPingEventAndReplayOverLoopback() throws {
        var executed: [String] = []
        let lock = NSLock()
        var handlers = PeerHandlers()
        handlers.execute = { button, phase in lock.lock(); executed.append("\(button):\(phase)"); lock.unlock() }
        let (sender, receiver) = try pair(port: 47_970, handlers: handlers)

        let reply = try XCTUnwrap(sender.request(type: "ping", body: "display"))
        let pointer = try XCTUnwrap(peerParsePointer(reply))
        XCTAssertGreaterThanOrEqual(pointer.idleMs, 0)
        XCTAssertNotNil(pointer.builtin)

        // A hand-over: the sender has decided, so the receiver runs it once.
        XCTAssertEqual(sender.request(type: "evt", body: "back:tap:\(peerForcedIdleMs)", attempts: 3), "executed")
        // The receiver's own comparison: a sender that says its pointer just moved keeps the press.
        XCTAssertEqual(sender.request(type: "evt", body: "forward:tap:-1"), "declined")
        // A channel with no handler for a packet type does not answer it.
        XCTAssertNil(sender.request(type: "desk", body: "-"))
        lock.lock(); XCTAssertEqual(executed, ["back:tap"]); lock.unlock()

        // The same datagram again (a retransmission, or a replay by someone listening): it gets the
        // same answer and is not run a second time.
        let datagram = PeerWire.encode(type: "evt", body: "gesture:tap:\(peerForcedIdleMs)", config: sender.config, channel: 1)
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        defer { close(fd) }
        var to = sockaddr_in()
        to.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); to.sin_family = sa_family_t(AF_INET)
        to.sin_port = receiver.port.bigEndian; to.sin_addr.s_addr = UInt32(0x7f00_0001).bigEndian
        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var answers: [String] = []
        for _ in 0..<3 {
            let sent = withUnsafePointer(to: &to) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                datagram.text.withCString { sendto(fd, $0, strlen($0), 0, address, socklen_t(MemoryLayout<sockaddr_in>.size)) } } }
            XCTAssertGreaterThan(sent, 0)
            var buffer = [UInt8](repeating: 0, count: 2048)
            let count = recv(fd, &buffer, buffer.count, 0)
            XCTAssertGreaterThan(count, 0)
            if count > 0, let ack = PeerWire.decode(String(decoding: buffer[0..<count], as: UTF8.self), config: sender.config, channel: 1) { answers.append(ack.body) }
        }
        XCTAssertEqual(answers, Array(repeating: "\(datagram.nonce):executed", count: 3))
        lock.lock(); XCTAssertEqual(executed, ["back:tap", "gesture:tap"], "three copies of one packet run once"); lock.unlock()

        // Another secret is not answered at all.
        var wrong = sender.config
        wrong.secret = "someone-else"
        XCTAssertNil(PeerSender(config: wrong, channel: 1).request(type: "ping", body: "display"))
        // Nor is the right secret on another channel's port.
        XCTAssertNil(PeerSender(config: sender.config, channel: 0).request(type: "ping", body: "display"))
    }

    func testAccessoryOnlyReceiverTakesOnlyItsButtons() throws {
        let (sender, _) = try pair(port: 47_980, accessory: true)
        XCTAssertTrue(["idle=", "waiting"].contains { try! XCTUnwrap(sender.request(type: "ping", body: "motion")).hasPrefix($0) })
        XCTAssertEqual(sender.request(type: "evt", body: "left:tap:\(peerForcedIdleMs)"), "declined", "a remote button on the mouse channel")
        XCTAssertEqual(sender.request(type: "evt", body: "back:down:\(peerForcedIdleMs)"), "declined", "only taps")
        XCTAssertNil(sender.request(type: "stat", body: "x"), "nothing but ping and evt")
        XCTAssertNil(sender.request(type: "desktop-action", body: UUID().uuidString))
    }
}
