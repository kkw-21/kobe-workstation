import XCTest
@testable import CaibanAgentKit

/// The ER1 wire format must stay byte-compatible with shared/peer_link.swift, which keeps
/// running on other Macs.
final class ER1Tests: XCTestCase {
    private func config(_ secret: String = "fixture-secret-not-a-real-one", accessory: Bool = false) -> PeerConfig {
        var config = PeerConfig()
        config.secret = secret
        config.accessoriesOnly = accessory
        return config
    }

    /// HMACs computed outside Swift (Python hmac/hashlib, and RFC 5869 HKDF for the accessory key).
    func testGoldenVectors() {
        let nonce = "11111111-2222-3333-4444-555555555555"
        let plain = PeerWire.encode(type: "evt", nonce: nonce, body: "back:tap:2147483647", config: config(), channel: 1, timestampMs: 1_765_000_000_000)
        XCTAssertEqual(plain.text, "ER1 evt 1765000000000 \(nonce) back:tap:2147483647 7a278a634368d0da2aae27ef127f79a4c7b4635cda7a1de3cb3be8e7388fd09f")
        XCTAssertEqual(plain.nonce, nonce)
        let accessory = PeerWire.encode(type: "evt", nonce: nonce, body: "back:tap:2147483647", config: config(accessory: true), channel: 1, timestampMs: 1_765_000_000_000)
        XCTAssertTrue(accessory.text.hasSuffix(" 65c00c134dcd44a44b37faaf6db34b09d3b98b960e139059c353d08575d0c02c"))
    }

    func testRoundTripAndRejections() throws {
        let now: Int64 = 1_765_000_000_000
        let text = PeerWire.encode(type: "ping", body: "display", config: config(), channel: 0, timestampMs: now).text
        let packet = try XCTUnwrap(PeerWire.decode(text, config: config(), channel: 0, nowMs: now + 1000))
        XCTAssertEqual(packet.type, "ping")
        XCTAssertEqual(packet.body, "display")
        XCTAssertEqual(packet.timestampMs, now)
        // Wrong secret, a changed body, a stale or future timestamp, a malformed line.
        XCTAssertNil(PeerWire.decode(text, config: config("another"), channel: 0, nowMs: now))
        XCTAssertNil(PeerWire.decode(text.replacingOccurrences(of: "display", with: "motion"), config: config(), channel: 0, nowMs: now))
        XCTAssertNil(PeerWire.decode(text, config: config(), channel: 0, nowMs: now + 30_000))
        XCTAssertNil(PeerWire.decode(text, config: config(), channel: 0, nowMs: now - 30_000))
        XCTAssertNotNil(PeerWire.decode(text, config: config(), channel: 0, nowMs: now + 29_999))
        XCTAssertNil(PeerWire.decode("ER1 ping \(now) n display", config: config(), channel: 0, nowMs: now))
        XCTAssertNil(PeerWire.decode(text.dropLast(1) + "z", config: config(), channel: 0, nowMs: now))
        XCTAssertNil(PeerWire.decode("ER2" + text.dropFirst(3), config: config(), channel: 0, nowMs: now))
    }

    /// test/accessory_route_check.swift, against the moved code: per-host and per-channel keys,
    /// and which buttons an accessory-only listener takes.
    func testAccessoryKeysArePerHostAndPerChannel() {
        let starbase = config(UUID().uuidString, accessory: true), marina = config(UUID().uuidString, accessory: true)
        let message = PeerWire.encode(type: "evt", body: "back:tap:1000", config: starbase, channel: 1).text
        XCTAssertEqual(PeerWire.decode(message, config: starbase, channel: 1)?.body, "back:tap:1000")
        XCTAssertNil(PeerWire.decode(message, config: marina, channel: 1))
        XCTAssertNil(PeerWire.decode(message, config: starbase, channel: 0))
        // A plain (two-Mac) link uses the secret itself on every channel, as before.
        let plain = PeerWire.encode(type: "stat", body: "-", config: config(), channel: 2).text
        XCTAssertNotNil(PeerWire.decode(plain, config: config(), channel: 0))
        XCTAssertTrue(accessoryButtonAllowed("back", channel: 1))
        XCTAssertTrue(accessoryButtonAllowed("mode_shift_tap", channel: 1))
        XCTAssertFalse(accessoryButtonAllowed("left", channel: 1))
        XCTAssertTrue(accessoryButtonAllowed("right", channel: 0))
        XCTAssertFalse(accessoryButtonAllowed("back", channel: 0))
        XCTAssertFalse(accessoryButtonAllowed("back", channel: 2))
    }

    func testNotchSealingRoundTrip() throws {
        let data = Data("{\"nonce\":\"n\"}".utf8)
        let sealed = try XCTUnwrap(PeerWire.sealNotch(data, direction: "request", config: config(), channel: 2))
        XCTAssertEqual(PeerWire.openNotch(sealed, direction: "request", config: config(), channel: 2), data)
        XCTAssertNil(PeerWire.openNotch(sealed, direction: "response", config: config(), channel: 2))
        XCTAssertNil(PeerWire.openNotch(sealed, direction: "request", config: config("another"), channel: 2))
    }

    func testPointerReplyParsing() {
        XCTAssertEqual(peerParsePointer("idle=120,display=3,builtin=1")?.idleMs, 120)
        XCTAssertEqual(peerParsePointer("idle=120,display=3,builtin=1")?.display, 3)
        XCTAssertEqual(peerParsePointer("idle=120,display=3,builtin=1")?.builtin, true)
        XCTAssertNil(peerParsePointer("idle=7")?.display)     // an older receiver
        XCTAssertNil(peerParsePointer("waiting"))
        XCTAssertTrue(peerPointerIsThere(localIdleMs: 500, peerIdleMs: 40))
        XCTAssertFalse(peerPointerIsThere(localIdleMs: 40, peerIdleMs: 40))
    }

    func testMacStateEncodingIsTheOldMenus() throws {
        var state = MacState()
        state.name = "Max (4)"; state.role = "sender"; state.mouse = "MX Master 4 SE"; state.mouseBridge = "ok"
        state.remote = "nodevice"; state.idleMs = 42; state.lastPress = "ok at 10:00:00"; state.version = "0123456789abcdef"
        XCTAssertEqual(state.encoded, "n=Max%20%284%29&r=sender&k=&m=MX%20Master%204%20SE&b=ok&v=nodevice&i=42&l=ok%20at%2010%3A00%3A00&ver=0123456789ab")
        var expected = state
        expected.version = "0123456789ab"
        XCTAssertEqual(MacState(encoded: state.encoded), expected)
        XCTAssertNil(MacState(encoded: "select-space:a:b"))
    }

    // MARK: - Against the old implementation itself

    /// Builds shared/peer_link.swift, untouched, into a small tool and exchanges packets with it
    /// in both directions, on the plain and the accessory-only key.
    func testInteroperatesWithOldImplementation() throws {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let old = repo.appendingPathComponent("shared/peer_link.swift")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: old.path), "old shared/peer_link.swift not found next to the package")
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("er1-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let main = work.appendingPathComponent("main.swift")
        try """
        import Foundation
        let args = CommandLine.arguments
        peerChannel = UInt16(args[2])!
        peerConfig.accessoriesOnly = args[3] == "1"
        if args[1] == "encode" {
            print(peerEncode(type: args[4], nonce: args[5], body: args[6]).text)
        } else if let packet = readLine().flatMap({ peerDecode($0) }) {
            print("ok \\(packet.type) \\(packet.nonce) \\(packet.body)")
        } else {
            print("rejected")
        }
        """.write(to: main, atomically: true, encoding: .utf8)
        let conf = work.appendingPathComponent("peer.conf")
        try "role = sender\nsecret = interop-secret\n".write(to: conf, atomically: true, encoding: .utf8)
        let tool = work.appendingPathComponent("old-er1").path
        let build = try run("/usr/bin/swiftc", ["-swift-version", "5", main.path, old.path, "-o", tool])
        XCTAssertEqual(build.status, 0, "the old peer_link.swift did not build: \(build.output)")

        func oldTool(_ arguments: [String], input: String? = nil) throws -> String {
            try run(tool, arguments, input: input, environment: ["KOBE_WORKSTATION_PEER_CONF": conf.path]).output.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        for accessory in [false, true] {
            for channel: UInt16 in [0, 1, 2] {
                let config = self.config("interop-secret", accessory: accessory)
                let nonce = UUID().uuidString
                // Old encodes, new decodes.
                let fromOld = try oldTool(["encode", String(channel), accessory ? "1" : "0", "evt", nonce, "haptic_tap:tap:2147483647"])
                let packet = try XCTUnwrap(PeerWire.decode(fromOld, config: config, channel: channel), "new decoder rejected the old encoder's packet: \(fromOld)")
                XCTAssertEqual(packet, PeerPacket(type: "evt", timestampMs: packet.timestampMs, nonce: nonce, body: "haptic_tap:tap:2147483647"))
                // The same fields through the new encoder give the same bytes.
                XCTAssertEqual(PeerWire.encode(type: "evt", nonce: nonce, body: "haptic_tap:tap:2147483647", config: config, channel: channel, timestampMs: packet.timestampMs).text, fromOld)
                // New encodes, old decodes.
                let fromNew = PeerWire.encode(type: "ack", nonce: nonce, body: "\(nonce):executed", config: config, channel: channel).text
                XCTAssertEqual(try oldTool(["decode", String(channel), accessory ? "1" : "0"], input: fromNew + "\n"), "ok ack \(nonce) \(nonce):executed")
                // And the old decoder refuses the new encoder's packet for another channel's key.
                if accessory {
                    XCTAssertEqual(try oldTool(["decode", String((channel + 1) % 3), "1"], input: fromNew + "\n"), "rejected")
                }
            }
        }
    }

    private func run(_ tool: String, _ arguments: [String], input: String? = nil, environment: [String: String] = [:]) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
        let output = Pipe(), stdin = Pipe()
        process.standardOutput = output
        process.standardError = output
        process.standardInput = stdin
        try process.run()
        if let input { stdin.fileHandleForWriting.write(Data(input.utf8)) }
        try stdin.fileHandleForWriting.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}
