import Foundation

/// Newline-delimited JSON: splits a byte stream into lines, whatever sizes the reads come in.
public struct LineFramer {
    public static let maxLine = 1 << 20
    private var buffer = Data()
    /// Set when a line grew past `maxLine` and was thrown away; the caller drops the connection.
    public private(set) var overflowed = false

    public init() {}

    /// Appends what was read and returns every complete line (without its newline, blank lines dropped).
    public mutating func feed(_ data: Data) -> [Data] {
        buffer.append(data)
        var lines: [Data] = []
        while let newline = buffer.firstIndex(of: 0x0A) {
            var line = buffer[buffer.startIndex..<newline]
            if line.last == 0x0D { line = line.dropLast() }
            if !line.isEmpty { lines.append(Data(line)) }
            buffer = Data(buffer[buffer.index(after: newline)...])
        }
        if buffer.count > LineFramer.maxLine {
            buffer.removeAll()
            overflowed = true
        }
        return lines
    }
}

/// How long to wait before the next connection attempt: 0.5 s, doubling, at most 15 s.
public struct Backoff {
    public var base: TimeInterval
    public var factor: Double
    public var cap: TimeInterval
    public private(set) var attempt = 0

    public init(base: TimeInterval = 0.5, factor: Double = 2, cap: TimeInterval = 15) {
        self.base = base
        self.factor = factor
        self.cap = cap
    }

    public mutating func next() -> TimeInterval {
        let delay = min(cap, base * pow(factor, Double(attempt)))
        attempt += 1
        return delay
    }

    public mutating func reset() { attempt = 0 }
}

/// The messages of the agent <-> hub protocol. One JSON object per line.
public enum HubMessage {
    public struct Command: Equatable {
        public let id: String
        public let kind: String
        public let payload: [String: Any]
        public static func == (a: Command, b: Command) -> Bool { a.id == b.id && a.kind == b.kind }
    }

    public static let snapshotKinds: Set<String> = ["displays.snapshot", "spaces.snapshot", "sessions.snapshot", "accessory.status"]
    public static let commandKinds: Set<String> = ["space.switch", "space.create", "space.close", "window.open", "config.apply"]

    static func line(_ object: [String: Any]) -> Data? {
        guard JSONSerialization.isValidJSONObject(object),
              var data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return nil }
        data.append(0x0A)   // JSON escapes any newline inside a string, so this is the only one
        return data
    }

    public static func hello(machine: String, version: String) -> Data? {
        line(["type": "hello", "machine": machine, "version": version])
    }

    public static func event(kind: String, payload: [String: Any], ts: Int64? = nil) -> Data? {
        line(["type": "event", "kind": kind, "ts": ts ?? Int64(Date().timeIntervalSince1970 * 1000), "payload": payload])
    }

    public static func result(id: String, ok: Bool, payload: [String: Any] = [:], error: String? = nil) -> Data? {
        var object: [String: Any] = ["type": "result", "id": id, "ok": ok, "payload": payload]
        if let error { object["error"] = error }
        return line(object)
    }

    /// A command line from the hub, or nil for anything else (bad JSON, another type, no id or kind).
    public static func command(from line: Data) -> Command? {
        guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              object["type"] as? String == "command",
              let id = object["id"] as? String, !id.isEmpty,
              let kind = object["kind"] as? String else { return nil }
        return Command(id: id, kind: kind, payload: object["payload"] as? [String: Any] ?? [:])
    }
}
