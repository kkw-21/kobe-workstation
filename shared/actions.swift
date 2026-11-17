// Action executor shared by config-driven bridges.
//
// An action is one line of text:
//   key:<combo>    synthetic keystroke, e.g. key:cmd+c
//   oskey:<combo>  keystroke via System Events (Spaces, Mission Control and
//                  some other system shortcuts only respond to this)
//   app:<name>     open or activate an app
//   url:<address>  open a URL
//   run:<command>  run a shell command
//   view:<what>    desktops  Mission Control with every desktop's preview open
//                  windows   the front app's windows
//                  desktop   move the windows aside to show the desktop
//                  (the same action again closes the view)
//   none           do nothing
//
// No top-level code, no dependency on any one bridge.

import ApplicationServices
import Dispatch
import Foundation

struct KeyCombo {
    let keyCode: CGKeyCode
    let flags: CGEventFlags
    let osModifiers: [String]
}

let keyCodeTable: [String: CGKeyCode] = [
    "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
    "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17,
    "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "9": 25, "7": 26, "8": 28, "0": 29,
    "o": 31, "u": 32, "i": 34, "p": 35, "l": 37, "j": 38, "k": 40, "n": 45, "m": 46,
    "return": 36, "enter": 36, "tab": 48, "space": 49, "delete": 51, "backspace": 51,
    "escape": 53, "esc": 53, "forward_delete": 117,
    "left": 123, "right": 124, "down": 125, "up": 126,
    "home": 115, "end": 119, "pageup": 116, "pagedown": 121,
    "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97,
    "f7": 98, "f8": 100, "f9": 101, "f10": 109, "f11": 103, "f12": 111,
    "f13": 105, "f14": 107, "f15": 113, "f16": 106, "f17": 64, "f18": 79, "f19": 80, "f20": 90,
    "minus": 27, "equal": 24, "comma": 43, "period": 47, "slash": 44,
    "semicolon": 41, "quote": 39, "backslash": 42, "grave": 50,
    "left_bracket": 33, "right_bracket": 30,
]

func parseKeyCombo(_ text: String) -> KeyCombo? {
    let parts = text.lowercased().split(separator: "+").map {
        $0.trimmingCharacters(in: .whitespaces)
    }
    var flags: CGEventFlags = []
    var osModifiers: [String] = []
    var keyName: String?

    for part in parts {
        switch part {
        case "cmd", "command":
            flags.insert(.maskCommand)
            osModifiers.append("command down")
        case "ctrl", "control":
            flags.insert(.maskControl)
            osModifiers.append("control down")
        case "opt", "option", "alt":
            flags.insert(.maskAlternate)
            osModifiers.append("option down")
        case "shift":
            flags.insert(.maskShift)
            osModifiers.append("shift down")
        default:
            keyName = part
        }
    }

    guard let keyName, let keyCode = keyCodeTable[keyName] else { return nil }
    return KeyCombo(keyCode: keyCode, flags: flags, osModifiers: osModifiers)
}

func actionLog(_ message: String) {
    let timestamp = ISO8601DateFormatter().string(from: Date())
    fputs("\(timestamp) \(message)\n", stderr)
    fflush(stderr)
}

private let modifierKeyCodes: [(CGEventFlags, CGKeyCode)] = [
    (.maskCommand, 55), (.maskControl, 59), (.maskAlternate, 58), (.maskShift, 56),
]

// Modifiers are pressed as real keys around the main key, the way a person
// chords them: some apps ignore synthetic events that only carry flags.
func tapCombo(_ combo: KeyCombo) {
    guard let source = CGEventSource(stateID: .hidSystemState) else { return }
    let activeModifiers = modifierKeyCodes.filter { combo.flags.contains($0.0) }

    var accumulated: CGEventFlags = []
    for (flag, keyCode) in activeModifiers {
        accumulated.insert(flag)
        let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true)
        down?.flags = accumulated
        down?.post(tap: .cghidEventTap)
        usleep(20_000)
    }

    let keyDown = CGEvent(keyboardEventSource: source, virtualKey: combo.keyCode, keyDown: true)
    let keyUp = CGEvent(keyboardEventSource: source, virtualKey: combo.keyCode, keyDown: false)
    keyDown?.flags = combo.flags
    keyUp?.flags = combo.flags
    keyDown?.post(tap: .cghidEventTap)
    usleep(60_000)
    keyUp?.post(tap: .cghidEventTap)

    for (flag, keyCode) in activeModifiers.reversed() {
        usleep(20_000)
        accumulated.remove(flag)
        let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false)
        up?.flags = accumulated
        up?.post(tap: .cghidEventTap)
    }
}

private func runProcess(_ executable: String, _ arguments: [String]) {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: executable)
    task.arguments = arguments
    do {
        try task.run()
        task.waitUntilExit()
    } catch {
        actionLog("failed to run \(executable): \(error)")
    }
}

// MARK: - Mission Control views

/// Mission Control is opened as an app: that needs no permission, and asking
/// again closes it. "1" shows the desktop, "2" the front app's windows.
private func missionControl(_ view: String? = nil) {
    runProcess("/usr/bin/open", ["-a", "Mission Control"] + (view.map { ["--args", $0] } ?? []))
}

/// While Mission Control is up, the Dock owns extra windows above the desktop.
func missionControlIsOpen() -> Bool {
    let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
    return windows.contains {
        ($0[kCGWindowOwnerName as String] as? String) == "Dock" && ($0[kCGWindowLayer as String] as? Int ?? -1) > 0
    }
}

/// Until this time (DispatchTime uptime, in nanoseconds) the pointer is being
/// moved by an action, not by the person. Whoever watches the pointer should
/// not read meaning into where it goes. Written by the action, read elsewhere.
nonisolated(unsafe) var bridgeMovingPointerUntil: UInt64 = 0

private func movePointer(to point: CGPoint) {
    CGWarpMouseCursorPosition(point)
    CGEvent(mouseEventSource: CGEventSource(stateID: .hidSystemState), mouseType: .mouseMoved,
            mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
}

/// Opens Mission Control and expands the desktops bar on every display.
/// macOS shows that bar as bare names until the pointer touches the top edge,
/// so the pointer is sent there for a moment and then put back.
func showAllDesktops() {
    if missionControlIsOpen() {
        actionLog("view:desktops: Mission Control is open, closing it")
        missionControl()
        return
    }
    guard let home = CGEvent(source: nil)?.location else { return }
    bridgeMovingPointerUntil = DispatchTime.now().uptimeNanoseconds + 5_000_000_000
    defer { bridgeMovingPointerUntil = DispatchTime.now().uptimeNanoseconds + 200_000_000 }
    missionControl()
    for _ in 0..<40 where !missionControlIsOpen() { usleep(25_000) }
    usleep(400_000)   // let the opening animation settle, or the touch is ignored
    var displays = [CGDirectDisplayID](repeating: 0, count: 8)
    var count: UInt32 = 0
    CGGetActiveDisplayList(8, &displays, &count)
    for display in displays.prefix(Int(count)) {
        let bounds = CGDisplayBounds(display)
        movePointer(to: CGPoint(x: bounds.midX, y: bounds.minY + 40))
        usleep(40_000)
        movePointer(to: CGPoint(x: bounds.midX, y: bounds.minY + 2))
        usleep(120_000)
    }
    movePointer(to: home)
}

/// Runs one action line. Returns false when the line cannot be understood.
@discardableResult
func runAction(_ action: String, label: String) -> Bool {
    let lowered = action.lowercased()
    if lowered.isEmpty || lowered == "none" || lowered == "off" { return true }
    guard let separator = action.firstIndex(of: ":") else {
        actionLog("\(label): malformed action '\(action)'")
        return false
    }
    let kind = action[..<separator].lowercased()
    let value = action[action.index(after: separator)...].trimmingCharacters(in: .whitespaces)

    switch kind {
    case "key":
        guard let combo = parseKeyCombo(value) else {
            actionLog("\(label): unknown key combo '\(value)'")
            return false
        }
        tapCombo(combo)
    case "oskey":
        guard let combo = parseKeyCombo(value) else {
            actionLog("\(label): unknown key combo '\(value)'")
            return false
        }
        let using = combo.osModifiers.isEmpty ? "" : " using {\(combo.osModifiers.joined(separator: ", "))}"
        runProcess("/usr/bin/osascript", ["-e", "tell application \"System Events\" to key code \(combo.keyCode)\(using)"])
    case "app":
        runProcess("/usr/bin/open", ["-a", value])
    case "url":
        runProcess("/usr/bin/open", [value])
    case "run":
        runProcess("/bin/zsh", ["-c", value])
    case "view":
        switch value.lowercased() {
        case "desktops": showAllDesktops()
        case "windows": missionControl("2")
        case "desktop": missionControl("1")
        default:
            actionLog("\(label): unknown view '\(value)'")
            return false
        }
    default:
        actionLog("\(label): unknown action kind '\(kind)'")
        return false
    }
    actionLog("\(label) -> \(action)")
    return true
}
