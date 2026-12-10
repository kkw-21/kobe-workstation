// HID++ 2.0: talks to a Logitech mouse directly, the way Logi Options+ does.
//
// A Logitech mouse handles its extra buttons itself unless the computer asks
// for them. Asking is called "diverting" a control: the mouse then stops doing
// its built-in thing for that button and reports presses on a vendor channel
// (HID usage page 0xFF43) instead. Diverting is not stored in the mouse: it is
// gone after the mouse is switched off or reconnects, so this file re-applies
// it whenever a mouse shows up and checks it now and then.
//
// Only Bluetooth mice are handled (device index 0xFF). A mouse behind a Bolt
// or Unifying receiver uses another index and is ignored.
//
// Options+ diverts the same buttons and would act on them too, so while its
// agent is running this file leaves every mouse alone.
//
// No top-level code. The bridge supplies what it wants through `HIDPPSetup`
// and receives button names through `onButton`.
//
// Moved from mouse/hidpp.swift. Added for the agent: `onStatus` (what is connected, for the hub),
// `refreshNow` (apply a new config at once instead of at the next 3 s tick) and `isStarted`.
// Nothing here opens a device until `start()` is called; the self-test never calls it.

import Darwin
import Foundation
import IOKit.hid

/// Control IDs (feature 0x1B04) and the names mouse.conf uses for them.
let hidppControlNames: [UInt16: String] = [
    0x0052: "middle",       // wheel click
    0x0053: "back",         // rear side button
    0x0056: "forward",      // front side button
    0x00C3: "gesture",      // thumb-rest button
    0x00C4: "mode_shift",   // button behind the wheel
    0x01A0: "haptic",       // MX Master 4 haptic thumb panel
]

/// What the bridge wants from every mouse.
struct HIDPPSetup: Equatable {
    /// Buttons that fire `<name>` when pressed.
    var plain = Set<String>()
    /// Buttons that fire `<name>_tap`, or `<name>_up/_down/_left/_right` when
    /// the mouse is moved while they are held.
    var gesture = Set<String>()
    /// For each gesture button, the directions that have an action. Movement
    /// in any other direction is not a swipe, so the release is still a tap.
    var swipes: [String: Set<String>] = [:]
    /// Travel, in millimetres, that turns a held gesture button into a swipe.
    var swipeMM = 10.0
    /// Pointer resolution to set, by product id (hex, lowercase) or "*".
    var dpi: [String: Int] = [:]
    /// Haptic pattern to play for an event ("swipe", "other_mac",
    /// "switch_screen", "switch_mac"), on mice that have a haptic motor.
    var pulses: [String: UInt8] = [:]
}

func hidppLog(_ message: String) {
    let timestamp = ISO8601DateFormatter().string(from: Date())
    fputs("\(timestamp) hid++: \(message)\n", stderr)
}

func optionsPlusIsRunning() -> Bool {
    var pids = [pid_t](repeating: 0, count: 8192)
    let count = proc_listallpids(&pids, Int32(MemoryLayout<pid_t>.size * pids.count))
    guard count > 0 else { return false }
    var path = [CChar](repeating: 0, count: 4096)
    for pid in pids.prefix(Int(count)) where pid > 0 {
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { continue }
        if String(cString: path).hasSuffix("/logioptionsplus_agent") { return true }
    }
    return false
}

/// One press of a gesture button, from going down to coming up.
struct HIDPPHold {
    var dx = 0, dy = 0                    // where the mouse is now, from where it was pressed
    var minX = 0, maxX = 0, minY = 0, maxY = 0
    // When each of those was reached, counted in movement reports: which came
    // first says which way the mouse travelled between them.
    var minXAt = 0, maxXAt = 0, minYAt = 0, maxYAt = 0
    var reports = 0
    var bounce = false                    // came too soon after the last release to be meant
    let downAt = Date()
}

final class HIDPPMouse {
    let device: IOHIDDevice
    let name: String
    let productID: String
    let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 64)

    var features: [UInt16: UInt8] = [:]
    var controls = Set<UInt16>()          // divertable controls this mouse has
    var applied: HIDPPSetup?              // nil = not set up
    var diverted: [UInt16: Bool] = [:]    // cid -> reports movement too
    var pressed = Set<UInt16>()
    var travel: [UInt16: HIDPPHold] = [:]
    var lastRelease: [UInt16: Date] = [:]
    var lastVerified = Date.distantPast
    var dpi = 1000                        // what the sensor reports movement in

    // One request waits for one reply at a time.
    var awaiting: (feature: UInt8, function: UInt8)?
    var reply: [UInt8]?

    init(device: IOHIDDevice) {
        self.device = device
        name = IOHIDDeviceGetProperty(device, kIOHIDProductKey as CFString) as? String ?? "Logitech mouse"
        let pid = IOHIDDeviceGetProperty(device, kIOHIDProductIDKey as CFString) as? Int ?? 0
        productID = String(pid, radix: 16)
    }

    deinit { buffer.deallocate() }
}

/// Haptic patterns an MX Master 4 can play, with Logitech's names for them.
let hidppPulseNames: [(pattern: UInt8, name: String)] = [
    (0, "Sharp state change"), (1, "Damp state change"), (2, "Sharp collision"), (3, "Damp collision"),
    (4, "Subtle collision"), (5, "Happy alert"), (6, "Angry alert"), (7, "Completed"),
    (8, "Square"), (9, "Wave"), (10, "Firework"), (11, "Mad"),
    (12, "Knock"), (13, "Jingle"), (14, "Ringing"), (27, "Whisper collision"),
]

/// Plays one pattern on every connected mouse that has a haptic motor, and
/// returns how many played it. For `MouseBridge --pulse <n>`: a separate short
/// run beside the bridge, which keeps the mouse open at the same time.
func hidppPulseOnce(_ pattern: UInt8) -> Int {
    let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
    IOHIDManagerSetDeviceMatching(manager, [kIOHIDVendorIDKey: 0x046D, kIOHIDDeviceUsagePageKey: 0xFF43] as CFDictionary)
    IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
    guard let devices = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice> else { return 0 }
    // Another software id than the bridge's, so neither reads the other's replies.
    let softwareID: UInt8 = 0x0C
    var played = 0
    for device in devices where IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone)) == kIOReturnSuccess {
        let box = HIDPPReplyBox()
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 64)
        defer { buffer.deallocate() }
        IOHIDDeviceRegisterInputReportCallback(device, buffer, 64, { context, _, _, _, reportID, report, length in
            guard let context else { return }
            let box = Unmanaged<HIDPPReplyBox>.fromOpaque(context).takeUnretainedValue()
            var bytes = Array(UnsafeBufferPointer(start: report, count: length))
            if bytes.first != UInt8(truncatingIfNeeded: reportID) { bytes.insert(UInt8(truncatingIfNeeded: reportID), at: 0) }
            // The answer to "which index is feature 0x19B0": root feature, function 0.
            if bytes.count >= 5, bytes[0] == 0x11, bytes[2] == 0x00, bytes[3] == box.softwareID { box.index = bytes[4] }
        }, Unmanaged.passUnretained(box).toOpaque())
        IOHIDDeviceScheduleWithRunLoop(device, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
        box.softwareID = softwareID
        func send(_ feature: UInt8, _ function: UInt8, _ params: [UInt8]) {
            var out = [UInt8](repeating: 0, count: 20)
            out[0] = 0x11; out[1] = 0xFF; out[2] = feature; out[3] = (function << 4) | softwareID
            for (offset, value) in params.enumerated() { out[4 + offset] = value }
            IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput, 0x11, out, out.count)
        }
        send(0x00, 0, [0x19, 0xB0])
        let deadline = Date().addingTimeInterval(0.6)
        while box.index == nil, Date() < deadline { CFRunLoopRunInMode(.defaultMode, 0.02, true) }
        if let index = box.index, index != 0 {
            send(index, 4, [pattern])
            played += 1
        }
        IOHIDDeviceRegisterInputReportCallback(device, buffer, 64, nil, nil)
        IOHIDDeviceUnscheduleFromRunLoop(device, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
    }
    // Let the last report leave before the process ends.
    CFRunLoopRunInMode(.defaultMode, 0.1, false)
    return played
}

final class HIDPPReplyBox {
    var softwareID: UInt8 = 0
    var index: UInt8?
}

final class HIDPPManager {
    static let shared = HIDPPManager()

    /// Called on the HID thread to learn what the bridge wants right now.
    var setup: () -> HIDPPSetup = { HIDPPSetup() }
    /// Called on the HID thread with "back", "middle_tap", "middle_left", ...
    var onButton: (String) -> Void = { _ in }

    /// True while a set-up mouse with a haptic motor is connected. Written on
    /// the HID thread and only read elsewhere, to skip work when it is false.
    private(set) var canPulse = false

    private var manager: IOHIDManager?
    private var runLoop: CFRunLoop?
    private var mice: [HIDPPMouse] = []
    private var busy = false
    private var standingDown = false
    private let softwareID: UInt8 = 0x0B
    /// A press that starts this soon after the same button came up is the
    /// force sensor chattering or a slip, not a second press.
    private let bounceInterval = 0.25
    /// At most one pulse in this long, so that several things happening at
    /// once (a swipe that also crosses to the other Mac, a pointer crossing
    /// two displays in a row) feel like one tick and not a rattle.
    private let pulseInterval = 0.3
    private var lastPulse = Date.distantPast
    /// A swipe is a short stroke. A mouse that goes further or faster than
    /// this while the button is down was being moved to point at something,
    /// and the press is a tap.
    private let flightMM = 50.0
    private let flightSpeed = 250.0       // millimetres a second

    /// Called on the HID thread whenever what is connected, or its state, changes.
    var onStatus: (([String: Any]) -> Void)?
    private(set) var isStarted = false

    func start() {
        guard !isStarted else { return }
        isStarted = true
        let thread = Thread { [self] in run() }
        thread.name = "caiban.hidpp"
        thread.start()
    }

    /// The config changed: set the mice up again now. Safe from any thread.
    func refreshNow() {
        guard let runLoop else { return }
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.defaultMode.rawValue) { [self] in tick() }
        CFRunLoopWakeUp(runLoop)
    }

    private var lastPublished = ""
    private func publish() {
        let devices: [[String: Any]] = mice.map { mouse in
            ["name": mouse.name, "product_id": mouse.productID, "ready": mouse.applied != nil,
             "haptic": mouse.features[0x19B0] != nil, "dpi": mouse.dpi,
             "buttons": mouse.diverted.keys.sorted().compactMap { hidppControlNames[$0] }]
        }
        let status: [String: Any] = ["devices": devices, "standing_down": standingDown,
                                     "state": standingDown ? "standing_down" : devices.isEmpty ? "disconnected"
                                        : devices.contains { $0["ready"] as? Bool == true } ? "connected" : "connecting"]
        // Said once per change, not once per tick.
        let key = (try? JSONSerialization.data(withJSONObject: status, options: [.sortedKeys])).map { String(decoding: $0, as: UTF8.self) } ?? ""
        guard key != lastPublished else { return }
        lastPublished = key
        onStatus?(status)
    }

    private func run() {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        self.manager = manager
        runLoop = CFRunLoopGetCurrent()
        // The HID++ channel of a Logitech Bluetooth device.
        IOHIDManagerSetDeviceMatching(manager, [
            kIOHIDVendorIDKey: 0x046D,
            kIOHIDDeviceUsagePageKey: 0xFF43,
        ] as CFDictionary)
        IOHIDManagerRegisterDeviceMatchingCallback(manager, { _, _, _, device in
            HIDPPManager.shared.attached(device)
        }, nil)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, { _, _, _, device in
            HIDPPManager.shared.detached(device)
        }, nil)
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
        let opened = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        if opened != kIOReturnSuccess {
            hidppLog("cannot open the HID manager (0x\(String(UInt32(bitPattern: opened), radix: 16))) - enable CaibanAgent under Privacy & Security > Input Monitoring")
        }
        let timer = CFRunLoopTimerCreateWithHandler(kCFAllocatorDefault, CFAbsoluteTimeGetCurrent() + 0.5, 3, 0, 0) { _ in
            HIDPPManager.shared.tick()
        }
        CFRunLoopAddTimer(CFRunLoopGetCurrent(), timer, .defaultMode)
        CFRunLoopRun()
    }

    // MARK: Devices

    private func attached(_ device: IOHIDDevice) {
        guard !mice.contains(where: { $0.device === device }) else { return }
        let mouse = HIDPPMouse(device: device)
        let opened = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone))
        guard opened == kIOReturnSuccess else {
            hidppLog("\(mouse.name): cannot open (0x\(String(UInt32(bitPattern: opened), radix: 16))) - enable CaibanAgent under Privacy & Security > Input Monitoring")
            return
        }
        IOHIDDeviceRegisterInputReportCallback(device, mouse.buffer, 64, { context, _, _, _, reportID, report, length in
            guard let context else { return }
            let mouse = Unmanaged<HIDPPMouse>.fromOpaque(context).takeUnretainedValue()
            var bytes = Array(UnsafeBufferPointer(start: report, count: length))
            if bytes.first != UInt8(truncatingIfNeeded: reportID) { bytes.insert(UInt8(truncatingIfNeeded: reportID), at: 0) }
            HIDPPManager.shared.received(bytes, from: mouse)
        }, Unmanaged.passUnretained(mouse).toOpaque())
        mice.append(mouse)
        hidppLog("\(mouse.name) (\(mouse.productID)) connected")
        publish()
    }

    private func detached(_ device: IOHIDDevice) {
        guard let index = mice.firstIndex(where: { $0.device === device }) else { return }
        hidppLog("\(mice[index].name) disconnected")
        IOHIDDeviceRegisterInputReportCallback(device, mice[index].buffer, 64, nil, nil)
        mice.remove(at: index)
        refreshCanPulse()
        publish()
    }

    // MARK: Requests

    /// Sends one HID++ request and waits briefly for its reply (the parameters
    /// that follow the 4-byte header). Runs the run loop while waiting, so
    /// button events keep flowing.
    private func call(_ mouse: HIDPPMouse, _ feature: UInt8, _ function: UInt8, _ params: [UInt8] = []) -> [UInt8]? {
        mouse.awaiting = (feature, (function << 4) | softwareID)
        mouse.reply = nil
        defer { mouse.awaiting = nil }
        guard send(mouse, feature, function, params) else { return nil }
        let deadline = Date().addingTimeInterval(0.6)
        while mouse.reply == nil, Date() < deadline {
            CFRunLoopRunInMode(.defaultMode, 0.02, true)
        }
        guard let reply = mouse.reply, reply.count > 4 else { return nil }
        return Array(reply.dropFirst(4))
    }

    /// Sends one request without waiting for the reply.
    @discardableResult
    private func send(_ mouse: HIDPPMouse, _ feature: UInt8, _ function: UInt8, _ params: [UInt8] = []) -> Bool {
        var out = [UInt8](repeating: 0, count: 20)
        out[0] = 0x11
        out[1] = 0xFF
        out[2] = feature
        out[3] = (function << 4) | softwareID
        for (offset, value) in params.prefix(16).enumerated() { out[4 + offset] = value }
        return IOHIDDeviceSetReport(mouse.device, kIOHIDReportTypeOutput, 0x11, out, out.count) == kIOReturnSuccess
    }

    // MARK: Haptics

    /// Plays the pattern configured for `event`, if any. Safe from any thread.
    func pulse(_ event: String) { pulse([event]) }

    /// Plays the pattern of the first of `events` that has one.
    func pulse(_ events: [String]) {
        guard let runLoop else { return }
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.defaultMode.rawValue) { [self] in
            for mouse in mice {
                if let event = events.first(where: { mouse.applied?.pulses[$0] != nil }) { play(event); return }
            }
        }
        CFRunLoopWakeUp(runLoop)
    }

    private func refreshCanPulse() {
        canPulse = !standingDown && mice.contains { $0.applied != nil && $0.features[0x19B0] != nil }
    }

    private func play(_ event: String) {
        guard Date().timeIntervalSince(lastPulse) >= pulseInterval else { return }
        for mouse in mice {
            guard let pattern = mouse.applied?.pulses[event], let haptic = mouse.features[0x19B0] else { continue }
            send(mouse, haptic, 4, [pattern])
            lastPulse = Date()
        }
    }

    private func received(_ bytes: [UInt8], from mouse: HIDPPMouse) {
        guard bytes.count >= 8, bytes[0] == 0x11 else { return }
        if let awaiting = mouse.awaiting {
            if bytes[2] == awaiting.feature, bytes[3] == awaiting.function {
                mouse.reply = bytes
                return
            }
            // Error reply: 11 ff ff <feature> <function> <code>
            if bytes[2] == 0xFF, bytes[3] == awaiting.feature, bytes[4] == awaiting.function {
                mouse.reply = []
                return
            }
        }
        guard bytes[3] & 0x0F == 0 else { return }   // someone else's reply
        let event = bytes[3] >> 4
        if let reprog = mouse.features[0x1B04], bytes[2] == reprog {
            guard mouse.applied != nil, !standingDown else { return }
            if event == 0 {
                var now = Set<UInt16>()
                for offset in stride(from: 4, to: 12, by: 2) {
                    let cid = UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1])
                    if cid != 0 { now.insert(cid) }
                }
                buttons(now, on: mouse)
            } else if event == 1 {
                let dx = Int(Int16(bitPattern: UInt16(bytes[4]) << 8 | UInt16(bytes[5])))
                let dy = Int(Int16(bitPattern: UInt16(bytes[6]) << 8 | UInt16(bytes[7])))
                moved(dx, dy, on: mouse)
            }
        } else if let status = mouse.features[0x1D4B], bytes[2] == status {
            // The mouse just reconnected and has forgotten its diversions.
            mouse.applied = nil
        }
    }

    // MARK: Buttons

    private func buttons(_ now: Set<UInt16>, on mouse: HIDPPMouse) {
        for cid in now.subtracting(mouse.pressed) {
            guard let name = hidppControlNames[cid], let movement = mouse.diverted[cid] else { continue }
            if movement {
                var hold = HIDPPHold()
                if let last = mouse.lastRelease[cid], hold.downAt.timeIntervalSince(last) < bounceInterval { hold.bounce = true }
                mouse.travel[cid] = hold
            } else {
                onButton(name)
            }
        }
        for cid in mouse.pressed.subtracting(now) {
            guard let name = hidppControlNames[cid], let hold = mouse.travel.removeValue(forKey: cid) else { continue }
            mouse.lastRelease[cid] = Date()
            let (button, outcome) = judge(hold, name, on: mouse)
            // One line per press, with what the mouse did meanwhile: this is
            // what swipe.mm is tuned from.
            let mm = { (counts: Int) in String(format: "%+.1f", Double(counts) * 25.4 / Double(mouse.dpi)) }
            let ms = Int(Date().timeIntervalSince(hold.downAt) * 1000)
            hidppLog("\(name) held \(ms) ms, ended \(mm(hold.dx)) \(mm(hold.dy)) mm (x \(mm(hold.minX))..\(mm(hold.maxX)), y \(mm(hold.minY))..\(mm(hold.maxY))) -> \(outcome)")
            if let button {
                if !button.hasSuffix("_tap") { play("swipe") }
                onButton(button)
            }
        }
        mouse.pressed = now
    }

    /// Decides, when a gesture button comes up, what the press was. Returns
    /// the button name to report (nil for none) and a word for the log.
    ///
    /// The whole press is looked at, not its first few millimetres: a hand
    /// often draws back a little before a stroke, or is still coming back from
    /// the last one, and the first movement would give the opposite direction.
    /// The stroke is the longest stretch the mouse covered, from one far point
    /// to the other, and its direction is the order they were reached in.
    private func judge(_ hold: HIDPPHold, _ name: String, on mouse: HIDPPMouse) -> (String?, String) {
        if hold.bounce { return (nil, "ignored (too soon after the last press)") }
        guard let setup = mouse.applied else { return (nil, "ignored (mouse not set up)") }
        let acrossX = hold.maxX - hold.minX
        let acrossY = hold.maxY - hold.minY
        let direction = acrossX >= acrossY
            ? (hold.minXAt < hold.maxXAt ? "right" : "left")
            : (hold.minYAt < hold.maxYAt ? "down" : "up")
        let stroke = Double(max(acrossX, acrossY)) * 25.4 / Double(mouse.dpi)
        guard stroke >= setup.swipeMM, setup.swipes[name]?.contains(direction) == true else {
            return ("\(name)_tap", "tap")
        }
        let seconds = max(0.05, Date().timeIntervalSince(hold.downAt))
        if stroke > flightMM || stroke / seconds > flightSpeed {
            return ("\(name)_tap", "tap (too far or too fast for a swipe: the mouse was being moved)")
        }
        return ("\(name)_\(direction)", direction)
    }

    private func moved(_ dx: Int, _ dy: Int, on mouse: HIDPPMouse) {
        for (cid, var hold) in mouse.travel {
            hold.reports += 1
            hold.dx += dx
            hold.dy += dy
            if hold.dx < hold.minX { hold.minX = hold.dx; hold.minXAt = hold.reports }
            if hold.dx > hold.maxX { hold.maxX = hold.dx; hold.maxXAt = hold.reports }
            if hold.dy < hold.minY { hold.minY = hold.dy; hold.minYAt = hold.reports }
            if hold.dy > hold.maxY { hold.maxY = hold.dy; hold.maxYAt = hold.reports }
            mouse.travel[cid] = hold
        }
    }

    // MARK: Setup

    private func tick() {
        guard !busy else { return }
        busy = true
        defer { busy = false }

        let optionsPlus = optionsPlusIsRunning()
        if optionsPlus != standingDown {
            standingDown = optionsPlus
            if optionsPlus {
                hidppLog("Logi Options+ is running: leaving the mouse buttons to it")
                for mouse in mice {
                    mouse.applied = nil
                    mouse.pressed = []
                    mouse.travel = [:]
                }
            } else {
                hidppLog("Logi Options+ is not running: reading the mouse buttons directly")
            }
        }
        defer { refreshCanPulse(); publish() }
        guard !standingDown else { return }

        let wanted = setup()
        for mouse in mice {
            if mouse.applied != wanted {
                configure(mouse, wanted)
            } else if Date().timeIntervalSince(mouse.lastVerified) > 20 {
                verify(mouse)
            }
        }
    }

    private func featureIndex(_ mouse: HIDPPMouse, _ feature: UInt16) -> UInt8? {
        if let known = mouse.features[feature] { return known }
        guard let reply = call(mouse, 0x00, 0, [UInt8(feature >> 8), UInt8(feature & 0xFF)]), reply[0] != 0 else {
            return nil
        }
        mouse.features[feature] = reply[0]
        return reply[0]
    }

    private func configure(_ mouse: HIDPPMouse, _ wanted: HIDPPSetup) {
        guard let reprog = featureIndex(mouse, 0x1B04) else {
            hidppLog("\(mouse.name): no answer yet")
            return
        }
        _ = featureIndex(mouse, 0x1D4B)
        _ = featureIndex(mouse, 0x19B0)

        if mouse.controls.isEmpty, let count = call(mouse, reprog, 0) {
            for index in 0..<count[0] {
                guard let info = call(mouse, reprog, 1, [index]) else { continue }
                let cid = UInt16(info[0]) << 8 | UInt16(info[1])
                if info[4] & 0x20 != 0, info[4] & 0x80 == 0 { mouse.controls.insert(cid) }   // divertable, not virtual
            }
            let unnamed = mouse.controls.filter { hidppControlNames[$0] == nil }.map { String($0, radix: 16) }
            let named = mouse.controls.compactMap { hidppControlNames[$0] }.sorted().joined(separator: " ")
            hidppLog("\(mouse.name): buttons available: \(named)" + (unnamed.isEmpty ? "" : " (unnamed: \(unnamed.joined(separator: " ")))"))
        }

        // Divert what the config names; hand everything else back to the mouse.
        var diverted: [UInt16: Bool] = [:]
        var complete = true
        for cid in mouse.controls.sorted() {
            guard let name = hidppControlNames[cid] else { continue }
            let movement = wanted.gesture.contains(name)
            let divert = movement || wanted.plain.contains(name)
            // bit0 divert, bit1 "divert is set", bit4 movement, bit5 "movement is set"
            let flags: UInt8 = 0x22 | (divert ? 0x01 : 0) | (movement ? 0x10 : 0)
            if call(mouse, reprog, 3, [UInt8(cid >> 8), UInt8(cid & 0xFF), flags, 0, 0]) == nil { complete = false }
            if divert { diverted[cid] = movement }
        }
        guard complete else {
            hidppLog("\(mouse.name): setup incomplete, will retry")
            return
        }
        mouse.diverted = diverted
        mouse.pressed = []
        mouse.travel = [:]

        // Options+ takes the wheels over for its own scrolling. Give them back
        // to macOS in case it was stopped without doing so.
        if let wheel = featureIndex(mouse, 0x2121), let mode = call(mouse, wheel, 1), mode[0] & 0x01 != 0 {
            _ = call(mouse, wheel, 2, [mode[0] & ~0x01])
            hidppLog("\(mouse.name): wheel handed back to macOS")
        }
        if let thumb = featureIndex(mouse, 0x2150), let status = call(mouse, thumb, 1), status[0] & 0x01 != 0 {
            _ = call(mouse, thumb, 2, [0x00, status[1] & 0x01])
            hidppLog("\(mouse.name): thumb wheel handed back to macOS")
        }

        // The MX Master 4 SE uses SmartShift Enhanced for its physical ratchet.
        if mouse.productID == "b042", let shift = featureIndex(mouse, 0x2111) {
            if let previous = call(mouse, shift, 1)?.first,
               previous == 1 || call(mouse, shift, 2, [1]) != nil,
               call(mouse, shift, 1)?.first == 1 {
                hidppLog("\(mouse.name): vertical wheel free-spin verified (previous mode \(previous))")
            } else {
                hidppLog("\(mouse.name): vertical wheel free-spin could not be verified")
            }
        }

        var dpiNote = ""
        if let sensor = featureIndex(mouse, 0x2201) {
            if let dpi = wanted.dpi[mouse.productID] ?? wanted.dpi["*"] {
                _ = call(mouse, sensor, 3, [0, UInt8((dpi >> 8) & 0xFF), UInt8(dpi & 0xFF)])
            }
            if let current = call(mouse, sensor, 2, [0]) {
                mouse.dpi = max(200, Int(current[1]) << 8 | Int(current[2]))
                dpiNote = ", pointer \(mouse.dpi) dpi"
            }
        }

        mouse.applied = wanted
        mouse.lastVerified = Date()
        let list = diverted.keys.sorted().compactMap { hidppControlNames[$0] }.joined(separator: " ")
        let swipeNote = wanted.swipes.isEmpty ? "" : ", swipe after \(Int(wanted.swipeMM)) mm"
        hidppLog("\(mouse.name): reading \(list.isEmpty ? "no buttons" : list)\(dpiNote)\(swipeNote)")
    }

    /// The mouse forgets its diversions when it sleeps or reconnects.
    private func verify(_ mouse: HIDPPMouse) {
        mouse.lastVerified = Date()
        guard let reprog = mouse.features[0x1B04], let cid = mouse.diverted.keys.sorted().first else { return }
        guard let report = call(mouse, reprog, 2, [UInt8(cid >> 8), UInt8(cid & 0xFF)]) else { return }
        if report[2] & 0x01 == 0 {
            hidppLog("\(mouse.name): buttons were reset, setting up again")
            mouse.applied = nil
        }
    }
}
