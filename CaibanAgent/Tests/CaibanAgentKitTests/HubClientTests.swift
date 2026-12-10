import XCTest
@testable import CaibanAgentKit

/// A hub that is only a Unix socket: accepts one client at a time and keeps the lines it gets.
final class FakeHub {
    let path: String
    private var listener: Int32 = -1
    private var client: Int32 = -1
    private let lock = NSLock()
    private var received: [[String: Any]] = []
    private var framer = LineFramer()
    private var accepted = 0

    init() {
        path = NSTemporaryDirectory() + "caiban-" + UUID().uuidString.prefix(8) + ".sock"
    }

    func listen() {
        unlink(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(path.utf8)) }
        let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        precondition(bound == 0 && Darwin.listen(fd, 4) == 0, "fake hub could not listen at \(path)")
        lock.lock(); listener = fd; lock.unlock()
        Thread.detachNewThread { [self] in
            while true {
                let connection = accept(fd, nil, nil)
                guard connection >= 0 else { return }
                lock.lock(); client = connection; accepted += 1; framer = LineFramer(); lock.unlock()
                var buffer = [UInt8](repeating: 0, count: 65536)
                while true {
                    let count = read(connection, &buffer, buffer.count)
                    guard count > 0 else { break }
                    lock.lock()
                    for line in framer.feed(Data(buffer[0..<count])) {
                        if let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] { received.append(object) }
                    }
                    lock.unlock()
                }
            }
        }
    }

    /// Closes the listener and the current connection: the hub "goes down".
    func shutdown() {
        lock.lock()
        if client >= 0 { close(client); client = -1 }
        if listener >= 0 { close(listener); listener = -1 }
        lock.unlock()
        unlink(path)
    }

    func send(_ object: [String: Any]) {
        var data = try! JSONSerialization.data(withJSONObject: object)
        data.append(0x0A)
        lock.lock(); let fd = client; lock.unlock()
        data.withUnsafeBytes { _ = write(fd, $0.baseAddress, $0.count) }
    }

    /// Sends raw bytes, to split a line across writes.
    func sendRaw(_ text: String) {
        lock.lock(); let fd = client; lock.unlock()
        let bytes = Array(text.utf8)
        _ = write(fd, bytes, bytes.count)
    }

    var messages: [[String: Any]] { lock.lock(); defer { lock.unlock() }; return received }
    var connections: Int { lock.lock(); defer { lock.unlock() }; return accepted }
    func clear() { lock.lock(); received = []; lock.unlock() }
}

final class HubClientTests: XCTestCase {
    private func eventually(_ what: String, timeout: TimeInterval = 5, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        XCTAssertTrue(condition(), what)
    }

    // MARK: framing

    func testLinesSurviveAnySplit() {
        var framer = LineFramer()
        XCTAssertEqual(framer.feed(Data("{\"a\":1}\n{\"b\"".utf8)), [Data("{\"a\":1}".utf8)])
        XCTAssertEqual(framer.feed(Data(":2}".utf8)), [])
        XCTAssertEqual(framer.feed(Data("\n\n{\"c\":3}\r\n".utf8)), [Data("{\"b\":2}".utf8), Data("{\"c\":3}".utf8)])
        XCTAssertFalse(framer.overflowed)
        // Every byte on its own.
        var slow = LineFramer(), lines: [Data] = []
        for byte in Array("{\"type\":\"command\"}\n".utf8) { lines += slow.feed(Data([byte])) }
        XCTAssertEqual(lines, [Data("{\"type\":\"command\"}".utf8)])
        // A line with no end is dropped, not grown forever.
        var flooded = LineFramer()
        XCTAssertEqual(flooded.feed(Data(repeating: 0x41, count: LineFramer.maxLine + 1)), [])
        XCTAssertTrue(flooded.overflowed)
    }

    func testMessagesAreSingleLinesOfTheAgreedShape() throws {
        let hello = try XCTUnwrap(HubMessage.hello(machine: "Desk", version: "1"))
        XCTAssertEqual(String(decoding: hello, as: UTF8.self), "{\"machine\":\"Desk\",\"type\":\"hello\",\"version\":\"1\"}\n")
        let event = try XCTUnwrap(HubMessage.event(kind: "input.button", payload: ["button": "line\nbreak"], ts: 5))
        XCTAssertEqual(event.filter { $0 == 0x0A }.count, 1, "a newline inside a value must not end the line")
        let decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: event) as? [String: Any])
        XCTAssertEqual(decoded["type"] as? String, "event")
        XCTAssertEqual(decoded["ts"] as? Int, 5)
        let failure = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(HubMessage.result(id: "x", ok: false, error: "timeout"))) as? [String: Any])
        XCTAssertEqual(failure["ok"] as? Bool, false)
        XCTAssertEqual(failure["error"] as? String, "timeout")
        XCTAssertNotNil(failure["payload"] as? [String: Any])

        let command = try XCTUnwrap(HubMessage.command(from: Data("{\"type\":\"command\",\"id\":\"7\",\"kind\":\"space.create\",\"payload\":{\"display_id\":\"D\"}}".utf8)))
        XCTAssertEqual(command.kind, "space.create")
        XCTAssertEqual(command.payload["display_id"] as? String, "D")
        XCTAssertNil(HubMessage.command(from: Data("{\"type\":\"command\",\"kind\":\"space.create\"}".utf8)), "no id")
        XCTAssertNil(HubMessage.command(from: Data("{\"type\":\"event\",\"id\":\"7\",\"kind\":\"x\"}".utf8)))
        XCTAssertNil(HubMessage.command(from: Data("not json".utf8)))
    }

    func testBackoffGrowsToItsCapAndResets() {
        var backoff = Backoff()
        XCTAssertEqual((0..<7).map { _ in backoff.next() }, [0.5, 1, 2, 4, 8, 15, 15])
        backoff.reset()
        XCTAssertEqual(backoff.next(), 0.5)
    }

    // MARK: against a socket

    func testHelloCommandsResultsAndReconnect() throws {
        let hub = FakeHub()
        hub.listen()
        defer { hub.shutdown() }
        let client = HubClient(socketPath: hub.path, machine: "Desk", version: "9.9", backoff: Backoff(base: 0.05, factor: 2, cap: 0.2))
        var commands: [HubMessage.Command] = []
        let commandLock = NSLock()
        client.onCommand = { command in
            commandLock.lock(); commands.append(command); commandLock.unlock()
            client.result(id: command.id, ok: command.kind == "space.switch", payload: ["status": "ok"], error: command.kind == "space.switch" ? nil : "unknown-kind")
        }
        client.publish(kind: "displays.snapshot", payload: ["machine": "Desk", "displays": []])   // before there is a connection
        client.start()
        defer { client.stop() }

        eventually("hello, then the snapshot published earlier") { hub.messages.count >= 2 }
        XCTAssertEqual(hub.messages[0]["type"] as? String, "hello")
        XCTAssertEqual(hub.messages[0]["machine"] as? String, "Desk")
        XCTAssertEqual(hub.messages[0]["version"] as? String, "9.9")
        XCTAssertEqual(hub.messages[1]["kind"] as? String, "displays.snapshot")
        XCTAssertNotNil(hub.messages[1]["ts"] as? Int)

        // Commands in, one of them split across two writes; garbage in between is skipped.
        hub.send(["type": "command", "id": "c1", "kind": "space.switch", "payload": ["space_uuid": "S"]])
        hub.sendRaw("this is not json\n{\"type\":\"command\",\"id\":\"c2\",")
        Thread.sleep(forTimeInterval: 0.05)
        hub.sendRaw("\"kind\":\"dance\",\"payload\":{}}\n")
        eventually("both results come back") { hub.messages.filter { $0["type"] as? String == "result" }.count == 2 }
        let results = hub.messages.filter { $0["type"] as? String == "result" }
        XCTAssertEqual(results.map { $0["id"] as? String }, ["c1", "c2"])
        XCTAssertEqual(results.map { $0["ok"] as? Bool }, [true, false])
        XCTAssertEqual(results[1]["error"] as? String, "unknown-kind")
        commandLock.lock(); XCTAssertEqual(commands.map(\.kind), ["space.switch", "dance"]); commandLock.unlock()

        // The hub goes away. Publishing must return at once, and nothing is lost that matters.
        hub.shutdown()
        eventually("the client notices") { !client.isConnected }
        let started = Date()
        for index in 0..<200 { client.publish(kind: "input.button", payload: ["button": "back", "n": index]) }
        client.publish(kind: "spaces.snapshot", payload: ["machine": "Desk", "revision": 1])
        client.publish(kind: "spaces.snapshot", payload: ["machine": "Desk", "revision": 2])
        client.result(id: "late", ok: true)
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.2, "publishing never waits for the hub")
        Thread.sleep(forTimeInterval: 0.4)      // several failed attempts, backing off

        // The hub comes back at the same path.
        hub.clear()
        hub.listen()
        eventually("it reconnects by itself") { hub.connections == 2 && hub.messages.count >= 4 }
        Thread.sleep(forTimeInterval: 0.1)
        let after = hub.messages
        XCTAssertEqual(after[0]["type"] as? String, "hello", "hello comes first on every connection")
        XCTAssertEqual(after.compactMap { $0["kind"] as? String }, ["displays.snapshot", "spaces.snapshot"], "the latest snapshot of each kind, and no stale button presses")
        XCTAssertEqual((after[2]["payload"] as? [String: Any])?["revision"] as? Int, 2)
        XCTAssertEqual(after.last?["id"] as? String, "late", "a result that could not be delivered is sent after reconnecting")
        XCTAssertEqual(client.connectionCount, 2)
    }

    func testNoHubAtAllIsQuietAndHarmless() {
        let path = NSTemporaryDirectory() + "caiban-absent-" + UUID().uuidString.prefix(8) + ".sock"
        let client = HubClient(socketPath: path, machine: "Desk", version: "1", backoff: Backoff(base: 0.05, factor: 2, cap: 0.1))
        client.start()
        let started = Date()
        for _ in 0..<1000 { client.publish(kind: "input.button", payload: ["button": "back"]) }
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.5)
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertFalse(client.isConnected)
        XCTAssertEqual(client.connectionCount, 0)
        client.stop()
    }
}
