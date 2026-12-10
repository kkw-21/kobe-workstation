import Foundation

/// The small command-line checks the old executables had (`--check-binding`, `MouseBridge --pulse`).
public enum AgentTools {
    /// What a button would do with the config in effect. Reads only.
    public static func binding(device: String, button: String) -> String? {
        ConfigStore.shared.load()
        switch device {
        case "mouse": return mappedAction(button, in: ConfigStore.shared.mouse.buttons) ?? "unassigned"
        case "vn11":
            guard AccessoryProfile.vn11.keys.contains(where: { $0.0 == button }) else { return nil }
            return ConfigStore.shared.vn11.buttons[button] ?? "default:" + button
        default: return nil
        }
    }

    /// Plays one pattern now: a short, shared open beside whatever holds the mouse.
    public static func pulse(_ argument: String?) -> Int32 {
        guard let argument, let pattern = UInt8(argument), hidppPulseNames.contains(where: { $0.pattern == pattern }) else {
            print("usage: CaibanAgent --pulse <n>   where <n> is one of:")
            for (pattern, name) in hidppPulseNames { print("  \(pattern)  \(name)") }
            return 64
        }
        let played = hidppPulseOnce(pattern)
        if played == 0 { print("no mouse with a haptic motor answered") }
        return played > 0 ? 0 : 1
    }
}
