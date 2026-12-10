import Foundation

/// The remote's settings: per-button overrides (buttons.conf) and what OK does (ok_mode).
/// The old bridge read both files from disk on every press; the agent holds them in memory.
public struct VN11Config: Equatable {
    /// button name -> action, only for buttons that have a valid override.
    public var buttons: [String: String] = [:]
    public var okMode = "typeless"   // typeless | codex

    public init() {}

    /// Same rules as the old `configuredAction`: the first line for a button wins, an older
    /// "placeholder -> action" keeps only the action, and an action the editor would refuse is
    /// ignored (the button then does its built-in thing).
    public static func parse(buttons text: String?, okMode: String?) -> VN11Config {
        var config = VN11Config()
        if let text {
            for (key, _) in AccessoryProfile.vn11.keys {
                if let value = AccessoryProfile.vn11.value(for: key, in: text), AccessoryProfile.validAction(value) {
                    config.buttons[key] = value
                }
            }
        }
        config.okMode = okMode?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "codex" ? "codex" : "typeless"
        return config
    }

    /// `config.apply` payload: {"buttons": {"right": "key:return"}, "ok_mode": "codex"}
    /// or {"text": "<buttons.conf>", "ok_mode": …}. Unknown buttons and invalid actions are refused.
    public init(json: [String: Any]) throws {
        if let mode = json["ok_mode"] {
            guard let mode = mode as? String, ["typeless", "codex"].contains(mode) else { throw ConfigError("ok_mode is typeless or codex") }
            okMode = mode
        }
        if let text = json["text"] as? String {
            buttons = VN11Config.parse(buttons: text, okMode: nil).buttons
        }
        let known = Set(AccessoryProfile.vn11.keys.map(\.0))
        for (key, value) in json["buttons"] as? [String: Any] ?? [:] {
            guard known.contains(key) else { throw ConfigError("unknown VN11 button '\(key)'") }
            guard let action = value as? String, AccessoryProfile.validAction(action) else { throw ConfigError("button '\(key)' has an action the remote cannot run") }
            buttons[key] = action
        }
        guard json["ok_mode"] != nil || json["text"] != nil || json["buttons"] != nil else {
            throw ConfigError("config needs ok_mode, buttons or text")
        }
    }
}
