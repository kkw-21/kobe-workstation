// Mouse bridge: makes a mouse's custom buttons follow the pointer across Macs.
//
// The bridge reads the extra buttons straight from the mouse (see hidpp.swift)
// and runs each button's action on whichever Mac has the pointer, using the
// shared peer link. Logi Options+ is not needed and must not be running: it
// would act on the same buttons, so the bridge stands down while it is.
//
// The same binary runs on every Mac. The Mac the mouse is connected to reads
// the buttons; with role = sender in peer.conf it hands each press to the
// other Mac when the pointer is there. Each Mac runs the action from its own
// mouse.conf, so only button names cross the network.
//
// Config: ~/.config/kobe-workstation/mouse.conf
//   <button> = <action>              back = key:cmd+c
//   <button>_tap / _up / _down / _left / _right = <action>
//                                    hold the button and move the mouse; a
//                                    direction with no line is not a swipe
//   swipe.mm = <2-60>                travel that makes a hold a swipe (10)
//   dpi = <number>                   pointer resolution, all mice
//   dpi.<product id> = <number>      one model, e.g. dpi.b042 = 1900
//   pulse.swipe = <0-14>             haptic pattern when a swipe is recognised
//   pulse.other_mac = <0-14>         haptic pattern when the other Mac ran it
//   pulse.here.builtin = <0-14, 27>  ... when the pointer arrives on this
//   pulse.here.external                  Mac's own screen, or its external
//   pulse.there.builtin                  display; `there` is the other Mac.
//   pulse.there.external                 One pattern per screen tells them apart.
//   pulse.switch_screen, pulse.switch_mac
//                                    used for a screen with no line of its own
//
//   MouseBridge --pulse <n>          play one pattern now, to feel it
//
// Still understood, for a Mac that keeps Options+: the older
//   <button> = <placeholder combo> -> <action>
// where Options+ sends the placeholder shortcut and the bridge swallows it.

import ApplicationServices
import Dispatch
import Foundation

setbuf(stderr, nil)
peerChannel = 1
AccessoryRouter.configureRole()

if let flag = CommandLine.arguments.firstIndex(of: "--pulse") {
    guard CommandLine.arguments.count > flag + 1, let pattern = UInt8(CommandLine.arguments[flag + 1]),
          hidppPulseNames.contains(where: { $0.pattern == pattern }) else {
        print("usage: MouseBridge --pulse <n>   where <n> is one of:")
        for (pattern, name) in hidppPulseNames { print("  \(pattern)  \(name)") }
        exit(64)
    }
    let played = hidppPulseOnce(pattern)
    if played == 0 { print("no mouse with a haptic motor answered") }
    exit(played > 0 ? 0 : 1)
}

struct MouseButton {
    let name: String
    let placeholder: KeyCombo?
    let action: String
}

struct MouseConfig {
    var buttons: [MouseButton] = []
    var dpi: [String: Int] = [:]
    var pulses: [String: UInt8] = [:]
    var swipeMM = 10.0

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
}

let mouseConfigPath = ProcessInfo.processInfo.environment["KOBE_WORKSTATION_MOUSE_CONF"]
    ?? "\(NSHomeDirectory())/.config/kobe-workstation/mouse.conf"
let modifierMask: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate, .maskShift]

func loadMouseConfig() -> MouseConfig {
    var config = MouseConfig()
    guard let contents = try? String(contentsOfFile: mouseConfigPath, encoding: .utf8) else { return config }
    for rawLine in contents.split(separator: "\n") {
        let line = rawLine.trimmingCharacters(in: .whitespaces)
        guard !line.isEmpty, !line.hasPrefix("#"), let eq = line.firstIndex(of: "=") else { continue }
        let name = line[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
        let rest = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
        if name == "dpi" || name.hasPrefix("dpi.") {
            guard let value = Int(rest), (200...8000).contains(value) else {
                actionLog("mouse.conf: '\(name)' needs a number between 200 and 8000")
                continue
            }
            config.dpi[name == "dpi" ? "*" : String(name.dropFirst(4))] = value
            continue
        }
        if name == "swipe.mm" {
            guard let value = Double(rest), (2...60).contains(value) else {
                actionLog("mouse.conf: 'swipe.mm' needs a number between 2 and 60")
                continue
            }
            config.swipeMM = value
            continue
        }
        if name.hasPrefix("pulse.") {
            guard let pattern = UInt8(rest), hidppPulseNames.contains(where: { $0.pattern == pattern }) else {
                actionLog("mouse.conf: '\(name)' needs a pattern number: 0 to 14, or 27")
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
            actionLog("mouse.conf: '\(name)' has an unknown placeholder '\(placeholderText)'")
            continue
        }
        config.buttons.append(MouseButton(name: name, placeholder: placeholder, action: action))
    }
    return config
}

// stateQueue guards the small shared state and is only ever held briefly: the
// event tap waits on it for every keystroke. Actions (which can take seconds)
// run on workQueue instead.
let stateQueue = DispatchQueue(label: "kobe-workstation.mouse.state")
let workQueue = DispatchQueue(label: "kobe-workstation.mouse.work")
nonisolated(unsafe) var buttons: [MouseButton] = []
nonisolated(unsafe) var wantedSetup = HIDPPSetup()
nonisolated(unsafe) var configModified = Date.distantPast
nonisolated(unsafe) var pendingByKeyCode: [CGKeyCode: String] = [:]
nonisolated(unsafe) var lastFired: [String: Date] = [:]
/// Taps read from the mouse that are waiting for, or in the middle of, their
/// action. The same tap again meanwhile is dropped: it was made before the
/// first one had shown anything, and with an action that toggles (Mission
/// Control) it would undo it. Swipes are not held back: two in a row are meant.
nonisolated(unsafe) var inFlight = Set<String>()

func reloadConfigIfChanged() {
    let attributes = try? FileManager.default.attributesOfItem(atPath: mouseConfigPath)
    let modified = attributes?[.modificationDate] as? Date ?? .distantPast
    guard modified != configModified else { return }
    configModified = modified
    let config = loadMouseConfig()
    buttons = config.buttons
    wantedSetup = config.hidppSetup
    actionLog("mouse: loaded \(buttons.count) button(s) from \(mouseConfigPath)")
    DispatchQueue.main.async { syncEventTap() }
}

func mappedAction(_ name: String, in mappings: [MouseButton]) -> String? {
    if let exact = mappings.first(where: { $0.name == name }) { return exact.action }
    guard name.hasSuffix("_tap") else { return nil }
    let base = String(name.dropLast(4))
    return mappings.first(where: { $0.name == base })?.action
}

func action(named name: String) -> String? {
    stateQueue.sync { mappedAction(name, in: buttons) }
}

/// With placeholders, the same press can arrive twice (once locally, once
/// from the other Mac) if Universal Control carries a placeholder across by
/// itself. Buttons read straight from the mouse arrive once, so a quick double
/// press of those is real and must not be dropped.
func shouldFire(_ name: String) -> Bool {
    stateQueue.sync {
        let now = Date()
        let usesPlaceholders = buttons.contains { $0.placeholder != nil }
        if usesPlaceholders, let last = lastFired[name], now.timeIntervalSince(last) < 0.25 { return false }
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
    if AccessoryRouter.shared.forward(name) {
        actionLog("mouse \(name) -> handled by the other Mac")
        HIDPPManager.shared.pulse("other_mac")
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
            guard let button = buttons.first(where: { $0.placeholder?.keyCode == keyCode && $0.placeholder?.flags == flags }) else {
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
nonisolated(unsafe) var eventTapSource: CFRunLoopSource?

/// Main thread. Only the older placeholder table needs the keyboard watched.
/// With every button read straight from the mouse there is no tap, so no
/// keystroke on this Mac waits for this process to let it through.
func syncEventTap() {
    let wanted = stateQueue.sync { buttons.contains { $0.placeholder != nil } }
    if wanted, eventTap == nil, AXIsProcessTrusted() {
        if startEventTap() { actionLog("mouse: watching for placeholder shortcuts") }
    } else if !wanted, let tap = eventTap {
        CGEvent.tapEnable(tap: tap, enable: false)
        if let source = eventTapSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        CFMachPortInvalidate(tap)
        eventTap = nil
        eventTapSource = nil
        stateQueue.sync { pendingByKeyCode.removeAll() }
        actionLog("mouse: no placeholder shortcuts in mouse.conf, keyboard left alone")
    }
}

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
    eventTapSource = source
    CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    CGEvent.tapEnable(tap: tap, enable: true)
    return true
}

// MARK: - Start

if CommandLine.arguments.dropFirst().first == "--check-binding" {
    guard CommandLine.arguments.count == 3 else { exit(64) }
    print(mappedAction(CommandLine.arguments[2], in: loadMouseConfig().buttons) ?? "unassigned")
    exit(0)
}
stateQueue.sync { reloadConfigIfChanged() }
let reloadTimer = DispatchSource.makeTimerSource(queue: stateQueue)
reloadTimer.schedule(deadline: .now() + 2, repeating: 2)
reloadTimer.setEventHandler { reloadConfigIfChanged() }
reloadTimer.resume()

peerLinkStart { name, _ in
    workQueue.async { performLocal(name, origin: "from the other Mac") }
}

if peerConfig.accessoriesOnly && peerConfig.role == "receiver" {
    actionLog("mouse: accessory receiver ready, no local input tap")
    dispatchMain()
}
AccessoryRouter.shared.start()

// Buttons read straight from the mouse this Mac is connected to.
HIDPPManager.shared.setup = { stateQueue.sync { wantedSetup } }
HIDPPManager.shared.onButton = { name in
    guard !name.hasSuffix("_tap") || stateQueue.sync(execute: { inFlight.insert(name).inserted }) else {
        actionLog("mouse \(name) ignored: the same press is still being carried out")
        return
    }
    workQueue.async {
        handleLocalPress(name)
        stateQueue.sync { _ = inFlight.remove(name) }
    }
}
HIDPPManager.shared.start()

// MARK: - Screen arrivals (haptic pulse for the screen the pointer arrives on)

/// Gives every screen a pulse of its own, so the hand knows which screen the
/// pointer has reached without the eyes looking for it: this Mac's built-in
/// screen and its external display, and the same two on the other Mac, where
/// the pointer goes through Universal Control.
///
/// Where the pointer is comes from PeerPointer (shared/peer_link.swift), the
/// same answer a button press is sent by. This only decides when to say so:
/// the pulse is for where the pointer ends up. One sweep can cross several
/// screens; each change restarts a short wait, and only the screen the pointer
/// is on when the wait runs out is announced, once.
final class ScreenAnnouncer {
    private let queue = DispatchQueue(label: "kobe-workstation.mouse.arrivals")
    /// The screen the last pulse was for ("here:<id>" or "there:<id>").
    private var announced: String?
    /// The screen the pointer has reached since, waiting out `settleMs`.
    private var arrival: (screen: String, events: [String])?
    private var changes = 0
    private let settleMs = 250

    func start() {
        PeerPointer.shared.observe(followsPeer: { HIDPPManager.shared.canPulse }) { [self] from, to in
            queue.async { [self] in changed(from, to) }
        }
        PeerPointer.shared.start()
        let now = PeerPointer.shared.current
        queue.async { [self] in if announced == nil { announced = screen(now).name } }
    }

    /// A screen's name here, and the config line for its pulse.
    private func screen(_ place: PeerPlace) -> (name: String, pulse: String?) {
        switch place {
        case .here(let id):
            return ("here:\(id)", CGDisplayIsBuiltin(id) != 0 ? "here.builtin" : "here.external")
        case .there(let id?, let builtin):
            // An older receiver does not say whether the display is built in.
            // On an Apple silicon Mac the built-in screen is display 1.
            return ("there:\(id)", builtin ?? (id == 1) ? "there.builtin" : "there.external")
        case .there(nil, _):
            return ("there:?", nil)
        }
    }

    private func changed(_ from: PeerPlace, _ to: PeerPlace) {
        let reached = screen(to)
        guard HIDPPManager.shared.canPulse else {
            // No mouse to tell: just keep up, so nothing is announced late.
            announced = reached.name
            arrival = nil
            return
        }
        switch (from, to) {
        case (.there, .here): actionLog("pointer: back on this Mac")
        case (.here, .there): actionLog("pointer: moved to the other Mac")
        case (.here, .here): actionLog("pointer: moved to another display")
        case (.there(let before, _), .there(let now, _)):
            if before != nil, before != now { actionLog("pointer: moved to another display on the other Mac") }
        }
        let previous = arrival?.screen ?? announced
        guard reached.name != previous else { return }
        let changedMac = previous.map { $0.hasPrefix("here") != reached.name.hasPrefix("here") } ?? false
        arrival = (reached.name, (reached.pulse.map { [$0] } ?? []) + [changedMac ? "switch_mac" : "switch_screen"])
        changes += 1
        let mine = changes
        queue.asyncAfter(deadline: .now() + .milliseconds(settleMs)) { [self] in
            guard mine == changes, let settled = arrival else { return }
            arrival = nil
            guard settled.screen != announced else { return }
            announced = settled.screen
            HIDPPManager.shared.pulse(settled.events)
        }
    }
}

let screenAnnouncer = ScreenAnnouncer()
screenAnnouncer.start()

// Accessibility is what lets the bridge press keys for an action, and what the
// placeholder tap needs. Without it, keep checking so the grant takes effect
// by itself, with no restart.
if AXIsProcessTrusted() {
    actionLog("mouse: ready (role=\(peerConfig.role))")
    syncEventTap()
} else {
    actionLog("mouse: cannot watch the keyboard yet - enable MouseBridge under Privacy & Security > Accessibility")
    let retryTimer = DispatchSource.makeTimerSource(queue: .main)
    retryTimer.schedule(deadline: .now() + 5, repeating: 5)
    retryTimer.setEventHandler {
        if AXIsProcessTrusted() {
            actionLog("mouse: ready (role=\(peerConfig.role))")
            syncEventTap()
            retryTimer.cancel()
        }
    }
    retryTimer.resume()
}

CFRunLoopRun()
