// Mouse bridge: makes a mouse's custom buttons follow the pointer across Macs.
//
// Logi Options+ only acts on the Mac the mouse is physically connected to, and
// it runs every custom button's action on that Mac no matter where Universal
// Control has the pointer. So Options+ is told to send a placeholder shortcut
// for each button instead (for example ctrl+opt+shift+cmd+1). This bridge
// swallows the placeholder and runs the button's real action on whichever Mac
// has the mouse, using the shared peer link.
//
// The same binary runs on every Mac. Each one maps placeholders pressed
// locally; the Mac with role = sender in peer.conf offers each press to the
// other Mac first.
//
// Config: ~/.config/kobe-workstation/mouse.conf
//   <button> = <placeholder combo> -> <action>

import ApplicationServices
import Dispatch
import Foundation

setbuf(stderr, nil)
peerChannel = 1

struct MouseButton {
    let name: String
    let placeholder: KeyCombo
    let action: String
}

let mouseConfigPath = ProcessInfo.processInfo.environment["KOBE_WORKSTATION_MOUSE_CONF"]
    ?? "\(NSHomeDirectory())/.config/kobe-workstation/mouse.conf"
let modifierMask: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate, .maskShift]

func loadMouseButtons() -> [MouseButton] {
    guard let contents = try? String(contentsOfFile: mouseConfigPath, encoding: .utf8) else { return [] }
    var buttons: [MouseButton] = []
    for rawLine in contents.split(separator: "\n") {
        let line = rawLine.trimmingCharacters(in: .whitespaces)
        guard !line.isEmpty, !line.hasPrefix("#"), let eq = line.firstIndex(of: "=") else { continue }
        let name = line[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
        let rest = String(line[line.index(after: eq)...])
        guard let arrow = rest.range(of: "->") else {
            actionLog("mouse.conf: '\(name)' needs '<placeholder> -> <action>'")
            continue
        }
        let placeholderText = rest[..<arrow.lowerBound].trimmingCharacters(in: .whitespaces)
        let action = rest[arrow.upperBound...].trimmingCharacters(in: .whitespaces)
        guard let placeholder = parseKeyCombo(placeholderText) else {
            actionLog("mouse.conf: '\(name)' has an unknown placeholder '\(placeholderText)'")
            continue
        }
        buttons.append(MouseButton(name: name, placeholder: placeholder, action: action))
    }
    return buttons
}

// stateQueue guards the small shared state and is only ever held briefly: the
// event tap waits on it for every keystroke. Actions (which can take seconds)
// run on workQueue instead.
let stateQueue = DispatchQueue(label: "kobe-workstation.mouse.state")
let workQueue = DispatchQueue(label: "kobe-workstation.mouse.work")
nonisolated(unsafe) var buttons: [MouseButton] = []
nonisolated(unsafe) var configModified = Date.distantPast
nonisolated(unsafe) var pendingByKeyCode: [CGKeyCode: String] = [:]
nonisolated(unsafe) var lastFired: [String: Date] = [:]

func reloadConfigIfChanged() {
    let attributes = try? FileManager.default.attributesOfItem(atPath: mouseConfigPath)
    let modified = attributes?[.modificationDate] as? Date ?? .distantPast
    guard modified != configModified else { return }
    configModified = modified
    buttons = loadMouseButtons()
    actionLog("mouse: loaded \(buttons.count) button(s) from \(mouseConfigPath)")
}

func action(named name: String) -> String? {
    stateQueue.sync { buttons.first { $0.name == name }?.action }
}

/// The same press can arrive twice (once locally, once from the other Mac) if
/// Universal Control ever carries a placeholder across by itself.
func shouldFire(_ name: String) -> Bool {
    stateQueue.sync {
        let now = Date()
        if let last = lastFired[name], now.timeIntervalSince(last) < 0.25 { return false }
        lastFired[name] = now
        return true
    }
}

func performLocal(_ name: String, origin: String) {
    guard shouldFire(name) else { return }
    guard let action = action(named: name) else {
        actionLog("mouse: no action for '\(name)' in mouse.conf")
        return
    }
    runAction(action, label: "mouse \(name) (\(origin))")
}

func handleLocalPress(_ name: String) {
    if peerConfig.role == "sender", peerForward(button: name) {
        actionLog("mouse \(name) -> handled by the other Mac")
        return
    }
    performLocal(name, origin: "local")
}

// MARK: - Event tap for placeholder shortcuts

let tapCallback: CGEventTapCallBack = { _, type, event, _ in
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        if let tap = eventTap { CGEvent.tapEnable(tap: tap, enable: true) }
        return Unmanaged.passUnretained(event)
    }
    let keyCode = CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))
    let flags = event.flags.intersection(modifierMask)

    return stateQueue.sync { () -> Unmanaged<CGEvent>? in
        if type == .keyDown {
            if pendingByKeyCode[keyCode] != nil { return nil }  // auto-repeat
            guard let button = buttons.first(where: { $0.placeholder.keyCode == keyCode && $0.placeholder.flags == flags }) else {
                return Unmanaged.passUnretained(event)
            }
            pendingByKeyCode[keyCode] = button.name
            return nil
        }
        // keyUp: the modifiers may already be released, so match by key alone.
        guard let name = pendingByKeyCode.removeValue(forKey: keyCode) else {
            return Unmanaged.passUnretained(event)
        }
        // Wait for Options+ to release the placeholder's modifiers, so they do
        // not leak into the real action.
        workQueue.asyncAfter(deadline: .now() + .milliseconds(40)) { handleLocalPress(name) }
        return nil
    }
}

nonisolated(unsafe) var eventTap: CFMachPort?

func startEventTap() -> Bool {
    let mask = CGEventMask(1 << CGEventType.keyDown.rawValue) | CGEventMask(1 << CGEventType.keyUp.rawValue)
    guard let tap = CGEvent.tapCreate(
        tap: .cgSessionEventTap,
        place: .headInsertEventTap,
        options: .defaultTap,
        eventsOfInterest: mask,
        callback: tapCallback,
        userInfo: nil
    ) else { return false }
    eventTap = tap
    let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
    CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    CGEvent.tapEnable(tap: tap, enable: true)
    return true
}

// MARK: - Start

stateQueue.sync { reloadConfigIfChanged() }
let reloadTimer = DispatchSource.makeTimerSource(queue: stateQueue)
reloadTimer.schedule(deadline: .now() + 2, repeating: 2)
reloadTimer.setEventHandler { reloadConfigIfChanged() }
reloadTimer.resume()

peerLinkStart { name, _ in
    workQueue.async { performLocal(name, origin: "from the other Mac") }
}

if startEventTap() {
    actionLog("mouse: watching for placeholder shortcuts (role=\(peerConfig.role))")
} else {
    // Without Accessibility the tap cannot be created. Presses forwarded by
    // the other Mac still run; keep retrying so the grant takes effect by
    // itself, with no restart.
    actionLog("mouse: cannot watch the keyboard yet - enable MouseBridge under Privacy & Security > Accessibility")
    let retryTimer = DispatchSource.makeTimerSource(queue: .main)
    retryTimer.schedule(deadline: .now() + 5, repeating: 5)
    retryTimer.setEventHandler {
        if startEventTap() {
            actionLog("mouse: watching for placeholder shortcuts (role=\(peerConfig.role))")
            retryTimer.cancel()
        }
    }
    retryTimer.resume()
}

CFRunLoopRun()
