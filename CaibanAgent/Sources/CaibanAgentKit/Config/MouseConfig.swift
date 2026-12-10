import ApplicationServices
import Foundation

// Mouse buttons. Moved from mouse/mouse_bridge.swift; the text format is the one mouse.conf has
// always had (see config/mouse.default.conf):
//   <button> = <action>              back = key:cmd+c
//   <button>_tap / _up / _down / _left / _right = <action>
//   swipe.mm = <2-60>   dpi = <number>   dpi.<product id> = <number>   pulse.<event> = <0-14, 27>
//   <button> = <placeholder combo> -> <action>     (older, for a Mac that keeps Options+)

public struct MouseButton {
    public let name: String
    let placeholder: KeyCombo?
    public let action: String
}

public struct MouseConfig {
    public var buttons: [MouseButton] = []
    public var dpi: [String: Int] = [:]
    public var pulses: [String: UInt8] = [:]
    public var swipeMM = 10.0
    /// Lines that were skipped, with why. A file read at start logs them; `config.apply` refuses them.
    public var warnings: [String] = []

    public init() {}

    /// What to ask of the mice: every button named here that a mouse has.
    var hidppSetup: HIDPPSetup {
        var setup = HIDPPSetup()
        setup.dpi = dpi
        setup.pulses = pulses
        setup.swipeMM = swipeMM
        let known = Set(hidppControlNames.values)
        for button in buttons {
            if known.contains(button.name) {
                setup.plain.insert(button.name)
            } else if let underscore = button.name.lastIndex(of: "_"),
                      ["tap", "up", "down", "left", "right"].contains(String(button.name[button.name.index(after: underscore)...])),
                      known.contains(String(button.name[..<underscore])) {
                let base = String(button.name[..<underscore])
                let part = String(button.name[button.name.index(after: underscore)...])
                setup.gesture.insert(base)
                if part != "tap" { setup.swipes[base, default: []].insert(part) }
            }
        }
        // A button with swipes reports on release, so it cannot also be plain.
        setup.plain.subtract(setup.gesture)
        return setup
    }

    public var usesPlaceholders: Bool { buttons.contains { $0.placeholder != nil } }

    public static func parse(_ contents: String) -> MouseConfig {
        var config = MouseConfig()
        for rawLine in contents.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#"), let eq = line.firstIndex(of: "=") else { continue }
            let name = line[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
            let rest = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            if name == "dpi" || name.hasPrefix("dpi.") {
                guard let value = Int(rest), (200...8000).contains(value) else {
                    config.warnings.append("'\(name)' needs a number between 200 and 8000")
                    continue
                }
                config.dpi[name == "dpi" ? "*" : String(name.dropFirst(4))] = value
                continue
            }
            if name == "swipe.mm" {
                guard let value = Double(rest), (2...60).contains(value) else {
                    config.warnings.append("'swipe.mm' needs a number between 2 and 60")
                    continue
                }
                config.swipeMM = value
                continue
            }
            if name.hasPrefix("pulse.") {
                guard let pattern = UInt8(rest), hidppPulseNames.contains(where: { $0.pattern == pattern }) else {
                    config.warnings.append("'\(name)' needs a pattern number: 0 to 14, or 27")
                    continue
                }
                config.pulses[String(name.dropFirst(6))] = pattern
                continue
            }
            guard let arrow = rest.range(of: "->") else {
                guard !rest.isEmpty else { continue }
                config.buttons.append(MouseButton(name: name, placeholder: nil, action: rest))
                continue
            }
            let placeholderText = rest[..<arrow.lowerBound].trimmingCharacters(in: .whitespaces)
            let action = rest[arrow.upperBound...].trimmingCharacters(in: .whitespaces)
            guard let placeholder = parseKeyCombo(placeholderText) else {
                config.warnings.append("'\(name)' has an unknown placeholder '\(placeholderText)'")
                continue
            }
            config.buttons.append(MouseButton(name: name, placeholder: placeholder, action: action))
        }
        return config
    }

    /// The hub's `config.apply` payload as conf text, so both forms go through one parser:
    ///   {"text": "<mouse.conf>"}   or
    ///   {"buttons": {"back": "key:cmd+c"}, "dpi": 1900 | {"*": 1900, "b042": 1600},
    ///    "pulses": {"switch_mac": 2}, "swipe_mm": 8}
    public static func confText(fromJSON json: [String: Any]) throws -> String {
        if let text = json["text"] as? String { return text }
        var lines: [String] = []
        func clean(_ value: String) throws -> String {
            guard value.rangeOfCharacter(from: .newlines) == nil else { throw ConfigError("a value contains a line break") }
            return value
        }
        for (name, action) in (json["buttons"] as? [String: Any] ?? [:]).sorted(by: { $0.key < $1.key }) {
            guard let action = action as? String, !name.contains("="), !name.hasPrefix("#") else { throw ConfigError("button '\(name)' needs an action string") }
            lines.append("\(try clean(name)) = \(try clean(action))")
        }
        if let dpi = json["dpi"] as? Int { lines.append("dpi = \(dpi)") }
        for (product, value) in (json["dpi"] as? [String: Any] ?? [:]).sorted(by: { $0.key < $1.key }) {
            guard let value = value as? Int else { throw ConfigError("dpi.\(product) needs a number") }
            lines.append(product == "*" ? "dpi = \(value)" : "dpi.\(try clean(product)) = \(value)")
        }
        for (event, value) in (json["pulses"] as? [String: Any] ?? [:]).sorted(by: { $0.key < $1.key }) {
            guard let value = value as? Int else { throw ConfigError("pulse.\(event) needs a number") }
            lines.append("pulse.\(try clean(event)) = \(value)")
        }
        if let swipe = json["swipe_mm"] as? NSNumber { lines.append("swipe.mm = \(swipe.doubleValue)") }
        guard !lines.isEmpty else { throw ConfigError("config needs \"text\" or at least one of buttons, dpi, pulses, swipe_mm") }
        return lines.joined(separator: "\n") + "\n"
    }
}

func mappedAction(_ name: String, in mappings: [MouseButton]) -> String? {
    if let exact = mappings.first(where: { $0.name == name }) { return exact.action }
    guard name.hasSuffix("_tap") else { return nil }
    let base = String(name.dropLast(4))
    return mappings.first(where: { $0.name == base })?.action
}

public struct ConfigError: LocalizedError {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// The kinds `runAction` understands (Support/Actions.swift). `config.apply` checks them up front,
/// so a typo is refused when it is applied and not found at the next press.
public func actionSyntaxValid(_ action: String) -> Bool {
    let lowered = action.lowercased()
    if lowered.isEmpty || lowered == "none" || lowered == "off" { return true }
    guard let separator = action.firstIndex(of: ":") else { return false }
    let kind = action[..<separator].lowercased()
    let value = action[action.index(after: separator)...].trimmingCharacters(in: .whitespaces)
    switch kind {
    case "key", "oskey": return parseKeyCombo(value) != nil
    case "app", "url", "run": return !value.isEmpty
    case "view": return ["desktops", "windows", "desktop"].contains(value.lowercased())
    default: return false
    }
}
