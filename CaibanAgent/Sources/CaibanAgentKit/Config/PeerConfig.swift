import Foundation

// MARK: - Peer configuration (~/.config/kobe-workstation/peer.conf, read only)
// Moved from shared/peer_link.swift. The file format is unchanged.

public struct PeerConfig: Equatable {
    public var role = "off"            // off | sender | receiver
    public var peerHost = ""           // sender only, e.g. Other-Mac.local
    public var port: UInt16 = 47811
    public var secret = ""
    public var timeoutMs = 250         // sender waits this long for the receiver
    public var activity = "cursor"     // cursor | session | hid

    /// A per-device link to a Mac that only takes accessory presses: its key is derived per channel.
    public var accessoriesOnly = false

    public init() {}

    public static func load(path: String) -> PeerConfig {
        guard let contents = try? String(contentsOfFile: path, encoding: .utf8) else { return PeerConfig() }
        return parse(contents)
    }

    public static func parse(_ contents: String) -> PeerConfig {
        var config = PeerConfig()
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
            default: break   // board_url: the agent never posts to the board
            }
        }
        return config
    }
}

/// What the three old processes each worked out for themselves at start.
public struct PeerSetup {
    /// peer.conf as written: what the menus' channel (2) uses.
    public var menu = PeerConfig()
    /// What the two accessory channels (0 remote, 1 mouse) use: accessory-receiver.conf when this
    /// Mac only takes presses, else peer.conf, promoted to a sender when per-host peers exist.
    public var accessory = PeerConfig()
    /// One per file in accessory-peers/: Macs that presses can be routed to.
    public var accessoryPeers: [PeerConfig] = []

    /// Moved from AccessoryRouter.configureRole() and AccessoryRouter.start().
    public static func resolve(peerConf: URL, directory: URL) -> PeerSetup {
        var setup = PeerSetup()
        setup.menu = PeerConfig.load(path: peerConf.path)
        setup.accessory = setup.menu
        let receiver = directory.appendingPathComponent("accessory-receiver.conf")
        let peersDir = directory.appendingPathComponent("accessory-peers")
        let files = ((try? FileManager.default.contentsOfDirectory(at: peersDir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "conf" }.sorted { $0.path < $1.path }
        if FileManager.default.fileExists(atPath: receiver.path) {
            var config = PeerConfig.load(path: receiver.path)
            config.accessoriesOnly = true
            setup.accessory = config
        } else if setup.accessory.role == "off", !files.isEmpty {
            setup.accessory.role = "sender"
        }
        guard setup.accessory.role == "sender" else { return setup }
        var seen = Set<String>()
        for file in files {
            var config = PeerConfig.load(path: file.path)
            guard config.role == "sender", !config.secret.isEmpty, !config.peerHost.isEmpty,
                  config.port < UInt16.max, seen.insert(config.peerHost.lowercased()).inserted else { continue }
            config.accessoriesOnly = true
            setup.accessoryPeers.append(config)
        }
        if !setup.accessoryPeers.isEmpty, !setup.accessory.peerHost.isEmpty, !setup.accessory.secret.isEmpty,
           !seen.contains(setup.accessory.peerHost.lowercased()) {
            setup.accessoryPeers.append(setup.accessory)
        }
        return setup
    }
}
