import Foundation

/// Where the agent keeps its own things, and the few switches it has. Everything has a default;
/// `agent.conf` in the state directory (key = value, read once at start) and the environment
/// override it. The agent never writes this file, and never writes under ~/.config.
public struct AgentSettings {
    /// ~/Library/Application Support/Caiban (CAIBAN_AGENT_STATE_DIR)
    public var stateDir: URL
    /// <stateDir>/agent.sock (CAIBAN_AGENT_SOCK)
    public var socketPath: String
    /// Name reported to the hub and to peers. nil = this Mac's name.
    public var machineName: String?
    /// Address the peer-link receiver binds to. nil = loopback only. "any" = every interface,
    /// which is what the old bridges did. (CAIBAN_PEER_BIND)
    public var peerBind: String?
    public var peerLink = true
    public var mouse = true
    public var vn11 = true
    /// Slow poll for what macOS has no notification for (never under 3 s).
    public var pollSeconds = 5.0
    public var spacesWindows = true
    public var notchRelay = true
    /// Answer `KobeWorkstationMenu --board-space local …` requests in place of the retired menu.
    public var legacyBoardInbox = false
    /// Folder holding the VN11 helper scripts (focus_codex.sh, …). nil = the old runtime's folder.
    public var vn11ScriptsDir: String?
    public var legacyConfigDir: URL
    public var legacyVN11Dir: URL

    public static var shared = AgentSettings.load()

    public static func load(environment: [String: String] = ProcessInfo.processInfo.environment) -> AgentSettings {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let state = environment["CAIBAN_AGENT_STATE_DIR"].map { URL(fileURLWithPath: $0) }
            ?? home.appendingPathComponent("Library/Application Support/Caiban")
        let conf = environment["CAIBAN_AGENT_CONF"] ?? state.appendingPathComponent("agent.conf").path
        return parse((try? String(contentsOfFile: conf, encoding: .utf8)) ?? "", stateDir: state, home: home, environment: environment)
    }

    public static func parse(_ text: String, stateDir: URL, home: URL, environment: [String: String] = [:]) -> AgentSettings {
        var settings = AgentSettings(
            stateDir: stateDir, socketPath: stateDir.appendingPathComponent("agent.sock").path,
            legacyConfigDir: home.appendingPathComponent(".config/kobe-workstation"),
            legacyVN11Dir: home.appendingPathComponent(".config/vn11-bridge"))
        func flag(_ value: String) -> Bool { ["on", "yes", "true", "1"].contains(value.lowercased()) }
        for rawLine in text.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.hasPrefix("#"), let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            guard !value.isEmpty else { continue }
            switch key {
            case "socket": settings.socketPath = (value as NSString).expandingTildeInPath
            case "machine": settings.machineName = value
            case "peer_bind": settings.peerBind = value
            case "peer_link": settings.peerLink = flag(value)
            case "mouse": settings.mouse = flag(value)
            case "vn11": settings.vn11 = flag(value)
            case "poll_seconds": settings.pollSeconds = max(3, Double(value) ?? settings.pollSeconds)
            case "spaces_windows": settings.spacesWindows = flag(value)
            case "notch_relay": settings.notchRelay = flag(value)
            case "legacy_board_inbox": settings.legacyBoardInbox = flag(value)
            case "vn11_scripts_dir": settings.vn11ScriptsDir = (value as NSString).expandingTildeInPath
            default: break
            }
        }
        if let socket = environment["CAIBAN_AGENT_SOCK"], !socket.isEmpty { settings.socketPath = socket }
        if let bind = environment["CAIBAN_PEER_BIND"], !bind.isEmpty { settings.peerBind = bind }
        return settings
    }

    /// The agent's own copy of a device's config, written by `config.apply`.
    public func stateFile(_ deviceKind: String) -> URL {
        stateDir.appendingPathComponent("config/\(deviceKind).json")
    }

    /// Old locations, read only: the starting config until the hub applies one.
    public var legacyMouseConf: URL {
        ProcessInfo.processInfo.environment["KOBE_WORKSTATION_MOUSE_CONF"].map { URL(fileURLWithPath: $0) }
            ?? legacyConfigDir.appendingPathComponent("mouse.conf")
    }
    public var legacyButtonsConf: URL {
        ProcessInfo.processInfo.environment["WORKSTATION_VN11_BUTTON_CONF"].map { URL(fileURLWithPath: $0) }
            ?? legacyVN11Dir.appendingPathComponent("buttons.conf")
    }
    public var legacyOkMode: URL { legacyVN11Dir.appendingPathComponent("ok_mode") }
    public var legacyPeerConf: URL {
        ProcessInfo.processInfo.environment["KOBE_WORKSTATION_PEER_CONF"].map { URL(fileURLWithPath: $0) }
            ?? legacyConfigDir.appendingPathComponent("peer.conf")
    }
    public var resolvedVN11ScriptsDir: String {
        if let vn11ScriptsDir { return vn11ScriptsDir }
        let saved = (try? String(contentsOf: legacyVN11Dir.appendingPathComponent("workdir"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return saved.isEmpty ? NSHomeDirectory() + "/Library/Application Support/VN11Bridge" : saved
    }
}
