import Foundation

/// The device configs the agent runs on, in memory.
///
/// Where a config comes from, in order:
///   1. the agent's own state file, <stateDir>/config/<device>.json, written by `config.apply`;
///   2. else the old file under ~/.config (read only), watched for changes so the old editors keep
///      working until the hub takes over. Once the hub has applied a config for a device, the old
///      file for that device is no longer followed.
/// A change reaches the bridges through `onMouse` / `onVN11` at once: nothing rereads on a timer.
public final class ConfigStore {
    public static let shared = ConfigStore()

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "caiban.config")
    private var settings = AgentSettings.shared
    private var mouseConfig = MouseConfig()
    private var vn11Config = VN11Config()
    private var versions: [String: String] = [:]     // device -> "legacy" or the hub's version
    private var watchers: [FileWatcher] = []

    public var onMouse: ((MouseConfig) -> Void)?
    public var onVN11: ((VN11Config) -> Void)?

    public init() {}

    public var mouse: MouseConfig { lock.lock(); defer { lock.unlock() }; return mouseConfig }
    public var vn11: VN11Config { lock.lock(); defer { lock.unlock() }; return vn11Config }
    public func version(_ device: String) -> String { lock.lock(); defer { lock.unlock() }; return versions[device] ?? "none" }

    /// Reads the starting configs. Writes nothing.
    public func load(settings: AgentSettings = .shared) {
        self.settings = settings
        for device in ["mouse", "vn11"] where !loadState(device) { loadLegacy(device) }
    }

    /// Follows the old files for devices the hub has not configured yet. Not called by the self-test.
    public func watchLegacy() {
        let paths = [("mouse", settings.legacyMouseConf.path), ("vn11", settings.legacyButtonsConf.path), ("vn11", settings.legacyOkMode.path)]
        watchers = paths.map { device, path in
            FileWatcher(path: path, queue: queue) { [weak self] in
                guard let self, self.version(device) == "legacy" || self.version(device) == "none" else { return }
                self.loadLegacy(device)
                self.notify(device)
            }
        }
    }

    private func notify(_ device: String) {
        if device == "mouse" { onMouse?(mouse) } else { onVN11?(vn11) }
    }

    private func loadLegacy(_ device: String) {
        if device == "mouse" {
            let text = try? String(contentsOf: settings.legacyMouseConf, encoding: .utf8)
            let config = MouseConfig.parse(text ?? "")
            for warning in config.warnings { agentLog("config", "mouse.conf: \(warning)") }
            lock.lock(); mouseConfig = config; versions["mouse"] = text == nil ? "none" : "legacy"; lock.unlock()
            agentLog("config", "mouse: \(config.buttons.count) button(s) from \(text == nil ? "nothing (no mouse.conf)" : settings.legacyMouseConf.path)")
        } else {
            let buttons = try? String(contentsOf: settings.legacyButtonsConf, encoding: .utf8)
            let mode = try? String(contentsOf: settings.legacyOkMode, encoding: .utf8)
            let config = VN11Config.parse(buttons: buttons, okMode: mode)
            lock.lock(); vn11Config = config; versions["vn11"] = buttons == nil && mode == nil ? "none" : "legacy"; lock.unlock()
            agentLog("config", "vn11: ok=\(config.okMode), \(config.buttons.count) override(s) from the old files")
        }
    }

    private func loadState(_ device: String) -> Bool {
        guard let data = try? Data(contentsOf: settings.stateFile(device)),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let version = object["version"] as? String, let config = object["config"] as? [String: Any] else { return false }
        do {
            try install(device, version: version, config: config)
            agentLog("config", "\(device): version \(version) from \(settings.stateFile(device).path)")
            return true
        } catch {
            agentLog("config", "\(device): state file ignored (\(error.localizedDescription)); using the old file")
            return false
        }
    }

    /// Validates and swaps the in-memory config. Throws without changing anything.
    private func install(_ device: String, version: String, config: [String: Any]) throws {
        switch device {
        case "mouse":
            let parsed = MouseConfig.parse(try MouseConfig.confText(fromJSON: config))
            if let first = parsed.warnings.first { throw ConfigError(first) }
            if let bad = parsed.buttons.first(where: { !actionSyntaxValid($0.action) }) {
                throw ConfigError("button '\(bad.name)' has an action that cannot run: \(bad.action)")
            }
            lock.lock(); mouseConfig = parsed; versions[device] = version; lock.unlock()
        case "vn11":
            let parsed = try VN11Config(json: config)
            lock.lock(); vn11Config = parsed; versions[device] = version; lock.unlock()
        default:
            throw ConfigError("unknown device_kind '\(device)'")
        }
    }

    /// `config.apply`: validate, write the state file atomically, then switch the running bridges
    /// over. A config that does not validate, or cannot be saved, changes nothing.
    public func apply(deviceKind: String, version: Any?, config: [String: Any]) throws -> [String: Any] {
        let versionText: String
        switch version {
        case let text as String: versionText = text
        case let number as NSNumber: versionText = number.stringValue
        default: throw ConfigError("version is required")
        }
        let previousMouse = mouse, previousVN11 = vn11, previousVersion = self.version(deviceKind)
        try install(deviceKind, version: versionText, config: config)
        do {
            let file = settings.stateFile(deviceKind)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let record: [String: Any] = ["device_kind": deviceKind, "version": versionText, "config": config,
                                         "applied_at": Int64(Date().timeIntervalSince1970 * 1000)]
            let data = try JSONSerialization.data(withJSONObject: record, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: file, options: .atomic)     // temporary file, then rename
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } catch {
            lock.lock(); mouseConfig = previousMouse; vn11Config = previousVN11; versions[deviceKind] = previousVersion; lock.unlock()
            throw ConfigError("could not save the config: \(error.localizedDescription)")
        }
        notify(deviceKind)
        return ["device_kind": deviceKind, "version": versionText]
    }
}
