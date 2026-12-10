import Foundation

/// What one Mac knows about itself, as the menus exchange it in a "stat" packet (channel 2).
/// Moved from menu/workstation_menu.swift; the encoding is unchanged so old menus read it.
/// The old menu filled it by running pgrep and reading the tails of the bridges' logs every 3 s;
/// the agent fills it from what its own modules know.
public struct MacState: Equatable {
    public var name = ""
    public var role = ""
    public var keyboard = ""           // physically connected keyboard, "" if none
    public var mouse = ""              // physically connected mouse, "" if none
    public var mouseBridge = "none"    // none | stopped | perm | ok
    public var remote = "stopped"      // sender: ok | nodevice | stopped; receiver: ok | stopped
    public var idleMs = 0              // how long ago this Mac's pointer moved
    public var lastPress = ""          // receiver: last press that arrived
    public var version = ""            // a peer that sends one also answers "desk"

    private static let allowed = CharacterSet.alphanumerics

    public var encoded: String {
        let fields = [("n", name), ("r", role), ("k", keyboard), ("m", mouse), ("b", mouseBridge),
                      ("v", remote), ("i", String(idleMs)), ("l", lastPress), ("ver", String(version.prefix(12)))]
        return fields.map { "\($0)=\($1.addingPercentEncoding(withAllowedCharacters: MacState.allowed) ?? "")" }
            .joined(separator: "&")
    }

    public init() {}

    public init?(encoded: String) {
        var values: [String: String] = [:]
        for pair in encoded.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            values[String(parts[0])] = String(parts[1]).removingPercentEncoding ?? ""
        }
        guard let name = values["n"], let role = values["r"] else { return nil }
        self.name = name
        self.role = role
        keyboard = values["k"] ?? ""
        mouse = values["m"] ?? ""
        mouseBridge = values["b"] ?? "none"
        remote = values["v"] ?? "stopped"
        idleMs = Int(values["i"] ?? "") ?? 0
        lastPress = values["l"] ?? ""
        version = values["ver"] ?? ""
    }

    public var dictionary: [String: Any] {
        ["name": name, "role": role, "keyboard": keyboard, "mouse": mouse, "mouse_bridge": mouseBridge,
         "remote": remote, "idle_ms": idleMs, "last_press": lastPress, "version": version]
    }
}
