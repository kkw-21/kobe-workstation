import ApplicationServices
import Foundation
import IOKit.hid

/// Keyboard and mouse activity, asked of the system when needed (no loop of its own).
/// Moved from shared/peer_link.swift (idle times) and menu/workstation_menu.swift (devices).
public enum InputActivity {
    private static let eventTypes: [CGEventType] = [
        .mouseMoved, .leftMouseDown, .rightMouseDown, .leftMouseDragged, .scrollWheel, .keyDown, .flagsChanged,
    ]

    public static func idleMs(_ state: CGEventSourceStateID) -> Int {
        let seconds = eventTypes
            .map { CGEventSource.secondsSinceLastEventType(state, eventType: $0) }
            .min() ?? 0
        return Int(seconds * 1000)
    }

    /// peer.conf `activity`: cursor | session | hid - how this Mac decides it has the mouse.
    public static func localIdleMs(_ activity: String) -> Int {
        switch activity {
        case "session": return idleMs(.combinedSessionState)
        case "hid": return idleMs(.hidSystemState)
        default: return PointerSampler.shared.idleMs
        }
    }

    /// Input this Mac itself received in the last few seconds (Universal Control hides it while
    /// the pointer is on another Mac).
    public static func personIsHere() -> Bool {
        CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: CGEventType(rawValue: ~0)!) < 20
    }

    /// Keyboards and mice physically connected to this Mac (Bluetooth or USB).
    /// Devices that only appear through Universal Control are not listed here.
    /// Lists devices without opening any, so it needs no grant and takes nothing from anyone.
    public static func externalDevices() -> (keyboard: String, mouse: String) {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerSetDeviceMatching(manager, nil)
        guard let devices = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice> else { return ("", "") }
        var keyboards = Set<String>()
        var mice = Set<String>()
        for device in devices {
            func property(_ key: String) -> Any? { IOHIDDeviceGetProperty(device, key as CFString) }
            guard let product = property(kIOHIDProductKey) as? String, !product.isEmpty,
                  let transport = property(kIOHIDTransportKey) as? String,
                  transport.contains("Bluetooth") || transport == "USB",
                  (property(kIOHIDBuiltInKey) as? Bool) != true,
                  !product.hasPrefix("V-"), !product.contains("Karabiner"), !product.contains("Backlight"),
                  (property(kIOHIDPrimaryUsagePageKey) as? Int) == kHIDPage_GenericDesktop else { continue }
            let usage = property(kIOHIDPrimaryUsageKey) as? Int
            if usage == kHIDUsage_GD_Mouse || usage == kHIDUsage_GD_Pointer { mice.insert(product) }
            // The VN11 remote presents itself as a keyboard; it has its own row.
            if usage == kHIDUsage_GD_Keyboard, product != "VN11", product != "D02" { keyboards.insert(product) }
        }
        let mouse = mice.sorted().first ?? ""
        // A mouse with extra keys also registers as a keyboard.
        let keyboard = keyboards.subtracting(mice).sorted().first ?? ""
        return (keyboard, mouse)
    }

    /// Devices matching a vendor/product filter, listed without opening them.
    public static func present(_ matching: [String: Any]) -> [String] {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerSetDeviceMatching(manager, matching as CFDictionary)
        guard let devices = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice> else { return [] }
        return Array(Set(devices.map { IOHIDDeviceGetProperty($0, kIOHIDProductKey as CFString) as? String ?? "unknown" })).sorted()
    }
}
