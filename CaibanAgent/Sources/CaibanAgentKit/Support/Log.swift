import Foundation

/// One log stream (stderr; launchd points it at a file). Hardware modules keep their old prefixes.
public func agentLog(_ scope: String, _ message: String) {
    let timestamp = ISO8601DateFormatter().string(from: Date())
    fputs("\(timestamp) \(scope): \(message)\n", stderr)
}

public enum AgentVersion {
    public static let string = "0.1.0"
}
