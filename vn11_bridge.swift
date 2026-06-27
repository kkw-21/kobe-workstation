import ApplicationServices
import AppKit
import CoreFoundation
import Darwin
import Dispatch
import Foundation
import IOKit.hid

setbuf(stderr, nil)
signal(SIGHUP, SIG_IGN)
atexit {
    fputs("VN11 bridge exiting\n", stderr)
    fflush(stderr)
}

final class ReportBuffer {
    let pointer: UnsafeMutablePointer<UInt8>
    let length: Int

    init(length: Int) {
        self.length = length
        self.pointer = UnsafeMutablePointer<UInt8>.allocate(capacity: length)
        self.pointer.initialize(repeating: 0, count: length)
    }

    deinit {
        pointer.deallocate()
    }
}

final class BridgeState {
    var gestureActive = false
    var sawZoomGesture = false
    var okKeyDown = false
    var startX = 0
    var startY = 0
    var lastX = 0
    var lastY = 0
    var zoomStartMetric = 0
    var zoomLastMetric = 0
    var lastFire = Date.distantPast
    var lastShutterFire = Date.distantPast
    var lastGeminiFire = Date.distantPast
    var lastClaudeFire = Date.distantPast
    var lastFunctionFire = Date.distantPast
    var hasPendingUpClick = false
    var pendingUpClickToken = 0
    var hasPendingDownClick = false
    var pendingDownClickToken = 0
    var hasPendingRightClick = false
    var pendingRightClickToken = 0

    func begin(x: Int, y: Int, mode: UInt8, zoomMetric: Int) {
        gestureActive = true
        sawZoomGesture = mode == 0x07
        startX = x
        startY = y
        lastX = x
        lastY = y
        zoomStartMetric = zoomMetric
        zoomLastMetric = zoomMetric
    }

    func update(x: Int, y: Int, mode: UInt8, zoomMetric: Int) {
        if mode == 0x07 {
            sawZoomGesture = true
        }
        lastX = x
        lastY = y
        zoomLastMetric = zoomMetric
    }

    func resetGesture() {
        gestureActive = false
        sawZoomGesture = false
        startX = 0
        startY = 0
        lastX = 0
        lastY = 0
        zoomStartMetric = 0
        zoomLastMetric = 0
    }
}

final class DeviceContext {
    let product: String
    let startedAt = Date()
    let state = BridgeState()

    init(product: String) {
        self.product = product
    }
}

var buffers: [ReportBuffer] = []
var contexts: [DeviceContext] = []
var registeredDeviceKeys = Set<String>()
let leftControlKeyCode: CGKeyCode = 59
let returnKeyCode: CGKeyCode = 36
let leftCommandKeyCode: CGKeyCode = 55
let qKeyCode: CGKeyCode = 12
let tabKeyCode: CGKeyCode = 48
let spaceKeyCode: CGKeyCode = 49
let leftArrowKeyCode: CGKeyCode = 123
let rightArrowKeyCode: CGKeyCode = 124
let debounceSeconds = 0.35
let upDoubleClickSeconds = 0.38
let downDoubleClickSeconds = 0.38
let rightDoubleClickSeconds = 0.38
let shutterDebounceSeconds = 0.8
let geminiDebounceSeconds = 1.0
let functionDebounceSeconds = 0.5
let logRawReports = false
let bridgeDirectory = FileManager.default.currentDirectoryPath
let statusFile = "\(bridgeDirectory)/vn11_bridge.status"
let focusCodexScript = "\(bridgeDirectory)/focus_codex.sh"
let openGeminiScript = "\(bridgeDirectory)/open_gemini.sh"
let openClaudeScript = "\(bridgeDirectory)/open_claude.sh"
let openYoutubeFunctionScript = "\(bridgeDirectory)/open_youtube_function.sh"
let openSlackChannelScript = "\(bridgeDirectory)/open_slack_channel.sh"

struct FocusSnapshot {
    let pid: pid_t
    let appName: String
    let window: AXUIElement
    let signature: String
    let mousePosition: CGPoint

    static func capture() -> FocusSnapshot? {
        guard AXIsProcessTrusted() else {
            return nil
        }

        let systemWide = AXUIElementCreateSystemWide()
        var focusedAppValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, "AXFocusedApplication" as CFString, &focusedAppValue) == .success,
              let focusedAppValue else {
            return nil
        }

        let appElement = focusedAppValue as! AXUIElement
        var pid: pid_t = 0
        guard AXUIElementGetPid(appElement, &pid) == .success, pid != getpid() else {
            return nil
        }

        var focusedWindowValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, "AXFocusedWindow" as CFString, &focusedWindowValue) == .success,
              let focusedWindowValue else {
            return nil
        }

        let windowElement = focusedWindowValue as! AXUIElement
        let appName = NSRunningApplication(processIdentifier: pid)?.localizedName ?? "pid:\(pid)"
        let title = axString(windowElement, attribute: "AXTitle")
        let role = axString(windowElement, attribute: "AXRole")
        let subrole = axString(windowElement, attribute: "AXSubrole")
        let position = axPoint(windowElement, attribute: "AXPosition")
        let size = axSize(windowElement, attribute: "AXSize")
        let signature = [
            "\(pid)",
            appName,
            role,
            subrole,
            title,
            "\(Int(position.x)),\(Int(position.y))",
            "\(Int(size.width))x\(Int(size.height))",
        ].joined(separator: "|")

        return FocusSnapshot(
            pid: pid,
            appName: appName,
            window: windowElement,
            signature: signature,
            mousePosition: CGEvent(source: nil)?.location ?? .zero
        )
    }

    func activate() -> Bool {
        let appActivated = NSRunningApplication(processIdentifier: pid)?
            .activate(options: []) ?? false
        usleep(80_000)

        let appElement = AXUIElementCreateApplication(pid)
        let focusResult = AXUIElementSetAttributeValue(appElement, "AXFocusedWindow" as CFString, window)
        let raiseResult = AXUIElementPerformAction(window, "AXRaise" as CFString)
        CGWarpMouseCursorPosition(mousePosition)

        return appActivated || focusResult == .success || raiseResult == .success
    }
}

func axString(_ element: AXUIElement, attribute: String) -> String {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
          let value else {
        return ""
    }
    return value as? String ?? ""
}

func axPoint(_ element: AXUIElement, attribute: String) -> CGPoint {
    var value: CFTypeRef?
    var point = CGPoint.zero
    guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
          let value,
          CFGetTypeID(value) == AXValueGetTypeID() else {
        return .zero
    }

    let axValue = value as! AXValue
    guard AXValueGetValue(axValue, .cgPoint, &point) else {
        return .zero
    }
    return point
}

func axSize(_ element: AXUIElement, attribute: String) -> CGSize {
    var value: CFTypeRef?
    var size = CGSize.zero
    guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
          let value,
          CFGetTypeID(value) == AXValueGetTypeID() else {
        return .zero
    }

    let axValue = value as! AXValue
    guard AXValueGetValue(axValue, .cgSize, &size) else {
        return .zero
    }
    return size
}

final class FocusHistory {
    private let queue = DispatchQueue(label: "com.kobe.vn11.focus-history")
    private var timer: DispatchSourceTimer?
    private var current: FocusSnapshot?
    private var history: [FocusSnapshot] = []
    private var suppressSamplingUntil = Date.distantPast
    private var lastTrustWarning = Date.distantPast

    func start() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.5, repeating: 0.6)
        timer.setEventHandler { [weak self] in
            self?.sample()
        }
        timer.resume()
        self.timer = timer
    }

    func jumpBack() {
        queue.async {
            self.sample()

            guard AXIsProcessTrusted() else {
                self.logTrustWarning()
                tapCommandTab()
                return
            }

            guard let current = self.current else {
                tapCommandTab()
                return
            }

            while !self.history.isEmpty {
                let target = self.history.removeFirst()
                guard target.signature != current.signature else {
                    continue
                }

                self.suppressSamplingUntil = Date().addingTimeInterval(0.8)
                if target.activate() {
                    self.push(current)
                    self.current = target
                    logAction("VN11", "jump_previous_window:\(target.appName)")
                    return
                }
            }

            tapCommandTab()
        }
    }

    private func sample() {
        guard Date() >= suppressSamplingUntil else {
            return
        }

        guard AXIsProcessTrusted() else { return }

        guard let snapshot = FocusSnapshot.capture() else {
            return
        }

        if let current, current.signature == snapshot.signature {
            self.current = snapshot
            return
        }

        if let current {
            push(current)
        }
        current = snapshot
    }

    private func push(_ snapshot: FocusSnapshot) {
        history.removeAll { $0.signature == snapshot.signature }
        history.insert(snapshot, at: 0)
        if history.count > 10 {
            history.removeLast(history.count - 10)
        }
    }

    private func logTrustWarning() {
        let now = Date()
        guard now.timeIntervalSince(lastTrustWarning) > 30 else {
            return
        }
        lastTrustWarning = now
        fputs("VN11 focus history needs Accessibility permission for VN11BridgeRuntime; falling back to command+tab.\n", stderr)
        fflush(stderr)
    }
}

let focusHistory = FocusHistory()

func writeBridgeStatus(mode: String, device: String, detail: String) {
    let safeDetail = detail
        .replacingOccurrences(of: "\n", with: " ")
        .replacingOccurrences(of: "\r", with: " ")
    let timestamp = ISO8601DateFormatter().string(from: Date())
    let content = """
    timestamp=\(timestamp)
    mode=\(mode)
    device=\(device)
    detail=\(safeDetail)
    pid=\(getpid())
    """

    do {
        try content.write(toFile: statusFile, atomically: true, encoding: .utf8)
    } catch {
        fputs("Failed to write bridge status: \(error)\n", stderr)
        fflush(stderr)
    }
}

func intProperty(_ device: IOHIDDevice, _ key: CFString) -> Int? {
    guard let value = IOHIDDeviceGetProperty(device, key) else {
        return nil
    }

    if CFGetTypeID(value) == CFNumberGetTypeID() {
        var result = 0
        CFNumberGetValue((value as! CFNumber), .intType, &result)
        return result
    }

    return nil
}

func stringProperty(_ device: IOHIDDevice, _ key: CFString) -> String? {
    IOHIDDeviceGetProperty(device, key) as? String
}

func productName(_ device: IOHIDDevice) -> String {
    stringProperty(device, kIOHIDProductKey as CFString) ?? "unknown"
}

func deviceKey(_ device: IOHIDDevice) -> String {
    let product = productName(device)
    let location = intProperty(device, kIOHIDLocationIDKey as CFString) ?? 0
    let address = stringProperty(device, "DeviceAddress" as CFString) ??
        stringProperty(device, kIOHIDSerialNumberKey as CFString) ??
        "no-address"
    return "\(product):\(location):\(address)"
}

func eventSource() -> CGEventSource? {
    guard let source = CGEventSource(stateID: .hidSystemState) else {
        fputs("Failed to create CGEventSource\n", stderr)
        return nil
    }
    return source
}

func logAction(_ deviceName: String, _ label: String) {
    let timestamp = ISO8601DateFormatter().string(from: Date())
    fputs("\(timestamp) \(deviceName) -> \(label)\n", stderr)
    fflush(stderr)
}

func iokitCodeString(_ code: IOReturn) -> String {
    String(format: "0x%08x", UInt32(bitPattern: code))
}

func tapKey(_ keyCode: CGKeyCode, flags: CGEventFlags = [], deviceName: String = "VN11", label: String) {
    guard let source = eventSource() else { return }

    let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true)
    let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false)

    down?.flags = flags
    up?.flags = []
    down?.post(tap: .cghidEventTap)
    usleep(60_000)
    up?.post(tap: .cghidEventTap)

    logAction(deviceName, label)
}

func tapControlQ() {
    guard let source = eventSource() else { return }

    let controlDown = CGEvent(keyboardEventSource: source, virtualKey: leftControlKeyCode, keyDown: true)
    let qDown = CGEvent(keyboardEventSource: source, virtualKey: qKeyCode, keyDown: true)
    let qUp = CGEvent(keyboardEventSource: source, virtualKey: qKeyCode, keyDown: false)
    let controlUp = CGEvent(keyboardEventSource: source, virtualKey: leftControlKeyCode, keyDown: false)

    controlDown?.flags = .maskControl
    qDown?.flags = .maskControl
    qUp?.flags = .maskControl
    controlUp?.flags = []

    controlDown?.post(tap: .cghidEventTap)
    usleep(20_000)
    qDown?.post(tap: .cghidEventTap)
    usleep(60_000)
    qUp?.post(tap: .cghidEventTap)
    usleep(20_000)
    controlUp?.post(tap: .cghidEventTap)

    logAction("VN11", "control+q")
}

func tapReturn() {
    tapKey(returnKeyCode, label: "return_or_enter")
}

func tapCommandTab() {
    guard let source = eventSource() else { return }

    let commandDown = CGEvent(keyboardEventSource: source, virtualKey: leftCommandKeyCode, keyDown: true)
    let tabDown = CGEvent(keyboardEventSource: source, virtualKey: tabKeyCode, keyDown: true)
    let tabUp = CGEvent(keyboardEventSource: source, virtualKey: tabKeyCode, keyDown: false)
    let commandUp = CGEvent(keyboardEventSource: source, virtualKey: leftCommandKeyCode, keyDown: false)

    commandDown?.flags = .maskCommand
    tabDown?.flags = .maskCommand
    tabUp?.flags = .maskCommand
    commandUp?.flags = []

    commandDown?.post(tap: .cghidEventTap)
    usleep(20_000)
    tabDown?.post(tap: .cghidEventTap)
    usleep(60_000)
    tabUp?.post(tap: .cghidEventTap)
    usleep(20_000)
    commandUp?.post(tap: .cghidEventTap)

    logAction("VN11", "command+tab_fallback")
}

func tapControlArrow(_ arrowKeyCode: CGKeyCode, label: String) {
    DispatchQueue.global(qos: .userInitiated).async {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        task.arguments = [
            "-e",
            "tell application \"System Events\" to key code \(arrowKeyCode) using control down",
        ]

        do {
            try task.run()
            task.waitUntilExit()
        } catch {
            fputs("Failed to run desktop switch osascript: \(error)\n", stderr)
            fflush(stderr)
            return
        }

        let timestamp = ISO8601DateFormatter().string(from: Date())
        fputs("\(timestamp) VN11 -> \(label)\n", stderr)
        fflush(stderr)
    }
}

func tapControlRightArrow() {
    tapControlArrow(rightArrowKeyCode, label: "control+right_arrow")
}

func tapControlLeftArrow() {
    tapControlArrow(leftArrowKeyCode, label: "control+left_arrow")
}

func tapCommandSpace() {
    DispatchQueue.global(qos: .userInitiated).async {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        task.arguments = [
            "-e",
            "tell application \"System Events\" to key code \(spaceKeyCode) using command down",
        ]

        do {
            try task.run()
            task.waitUntilExit()
        } catch {
            fputs("Failed to run command+space osascript: \(error)\n", stderr)
            fflush(stderr)
            return
        }

        let timestamp = ISO8601DateFormatter().string(from: Date())
        fputs("\(timestamp) VN11 -> command+space\n", stderr)
        fflush(stderr)
    }
}

func openNewTerminal() {
    DispatchQueue.global(qos: .userInitiated).async {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        task.arguments = [
            "-e",
            "tell application \"Terminal\" to activate",
            "-e",
            "tell application \"Terminal\" to do script \"\"",
        ]

        do {
            try task.run()
            task.waitUntilExit()
        } catch {
            fputs("Failed to open Terminal: \(error)\n", stderr)
            fflush(stderr)
            return
        }

        let timestamp = ISO8601DateFormatter().string(from: Date())
        fputs("\(timestamp) VN11 -> open_terminal\n", stderr)
        fflush(stderr)
    }
}

func openSlackChannel() {
    DispatchQueue.global(qos: .userInitiated).async {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: openSlackChannelScript)

        do {
            try task.run()
            task.waitUntilExit()
        } catch {
            fputs("Failed to run open_slack_channel.sh: \(error)\n", stderr)
            fflush(stderr)
            return
        }

        let timestamp = ISO8601DateFormatter().string(from: Date())
        fputs("\(timestamp) VN11 -> open_slack_channel\n", stderr)
        fflush(stderr)
    }
}

func jumpToPreviousContext() {
    focusHistory.jumpBack()
}

func focusCodex(deviceName: String = "VN11") {
    DispatchQueue.global(qos: .userInitiated).async {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: focusCodexScript)

        do {
            try task.run()
            task.waitUntilExit()
        } catch {
            fputs("Failed to run focus_codex.sh: \(error)\n", stderr)
            fflush(stderr)
            return
        }

        logAction(deviceName, "focus_codex")
    }
}

func fireShutterFocus(state: BridgeState) {
    let now = Date()
    guard now.timeIntervalSince(state.lastShutterFire) >= shutterDebounceSeconds else {
        return
    }

    state.lastShutterFire = now
    focusCodex()
}

func openGemini(deviceName: String = "VN11") {
    DispatchQueue.global(qos: .userInitiated).async {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: openGeminiScript)

        do {
            try task.run()
            task.waitUntilExit()
        } catch {
            fputs("Failed to run open_gemini.sh: \(error)\n", stderr)
            fflush(stderr)
            return
        }

        logAction(deviceName, "open_gemini")
    }
}

func fireGemini(state: BridgeState) {
    let now = Date()
    guard now.timeIntervalSince(state.lastGeminiFire) >= geminiDebounceSeconds else {
        return
    }

    state.lastGeminiFire = now
    openGemini()
}

func openClaude(deviceName: String = "VN11") {
    DispatchQueue.global(qos: .userInitiated).async {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: openClaudeScript)

        do {
            try task.run()
            task.waitUntilExit()
        } catch {
            fputs("Failed to run open_claude.sh: \(error)\n", stderr)
            fflush(stderr)
            return
        }

        logAction(deviceName, "open_claude")
    }
}

func fireClaude(state: BridgeState) {
    let now = Date()
    guard now.timeIntervalSince(state.lastClaudeFire) >= geminiDebounceSeconds else {
        return
    }

    state.lastClaudeFire = now
    openClaude()
}

func looksLikeOkFrame(x: Int, y: Int, mode: UInt8) -> Bool {
    guard mode == 0x04 else { return false }
    return (x == 0x41f4 && y == 0x1f) || (x == 0xe514 && y == 0x26)
}

func looksLikeFunctionFrame(x: Int, y: Int, mode: UInt8) -> Bool {
    guard mode == 0x04 else { return false }
    return (x == 0xc948 && y == 0x4f) ||
        (x == 0x2998 && y == 0x4b) ||
        (x == 0xa554 && y == 0x2a)
}

func fireFunctionKey(state: BridgeState) {
    let now = Date()
    guard now.timeIntervalSince(state.lastFunctionFire) >= functionDebounceSeconds else {
        return
    }

    state.lastFunctionFire = now
    DispatchQueue.global(qos: .userInitiated).async {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: openYoutubeFunctionScript)

        do {
            try task.run()
            task.waitUntilExit()
        } catch {
            fputs("Failed to run open_youtube_function.sh: \(error)\n", stderr)
            fflush(stderr)
            return
        }

        let timestamp = ISO8601DateFormatter().string(from: Date())
        fputs("\(timestamp) VN11 -> open_youtube_function\n", stderr)
        fflush(stderr)
    }
}

func fireAction(_ action: () -> Void, state: BridgeState) {
    let now = Date()
    guard now.timeIntervalSince(state.lastFire) >= debounceSeconds else {
        return
    }

    state.lastFire = now
    action()
}

func handleUpGesture(state: BridgeState) {
    if state.hasPendingUpClick {
        state.hasPendingUpClick = false
        state.pendingUpClickToken += 1
        tapCommandSpace()
        return
    }

    state.hasPendingUpClick = true
    state.pendingUpClickToken += 1
    let token = state.pendingUpClickToken

    DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + upDoubleClickSeconds) {
        guard state.hasPendingUpClick && state.pendingUpClickToken == token else {
            return
        }

        state.hasPendingUpClick = false
        tapControlRightArrow()
    }
}

func handleDownGesture(state: BridgeState) {
    if state.hasPendingDownClick {
        state.hasPendingDownClick = false
        state.pendingDownClickToken += 1
        openNewTerminal()
        return
    }

    state.hasPendingDownClick = true
    state.pendingDownClickToken += 1
    let token = state.pendingDownClickToken

    DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + downDoubleClickSeconds) {
        guard state.hasPendingDownClick && state.pendingDownClickToken == token else {
            return
        }

        state.hasPendingDownClick = false
        tapControlLeftArrow()
    }
}

func handleRightGesture(state: BridgeState) {
    if state.hasPendingRightClick {
        state.hasPendingRightClick = false
        state.pendingRightClickToken += 1
        openSlackChannel()
        return
    }

    state.hasPendingRightClick = true
    state.pendingRightClickToken += 1
    let token = state.pendingRightClickToken

    DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + rightDoubleClickSeconds) {
        guard state.hasPendingRightClick && state.pendingRightClickToken == token else {
            return
        }

        state.hasPendingRightClick = false
        tapReturn()
    }
}

func classifyAndFireGesture(state: BridgeState) {
    if state.sawZoomGesture {
        let zoomDelta = state.zoomLastMetric - state.zoomStartMetric
        fputs("VN11 zoom gesture delta=\(zoomDelta) start=\(state.zoomStartMetric) end=\(state.zoomLastMetric)\n", stderr)
        fflush(stderr)

        if zoomDelta < -3 {
            fireGemini(state: state)
        } else if zoomDelta > 3 {
            fireClaude(state: state)
        }

        return
    }

    let dx = state.lastX - state.startX
    let dy = state.lastY - state.startY
    let absDx = abs(dx)
    let absDy = abs(dy)
    fputs("VN11 gesture dx=\(dx) dy=\(dy) start=(\(state.startX),\(state.startY)) end=(\(state.lastX),\(state.lastY))\n", stderr)
    fflush(stderr)

    if absDy > 15 && absDy > absDx * 2 {
        if dy > 0 {
            handleUpGesture(state: state)
        } else {
            handleDownGesture(state: state)
        }
        return
    }

    if absDy > 15 {
        if dy > 0 {
            handleUpGesture(state: state)
        } else {
            handleDownGesture(state: state)
        }
        return
    }

    if absDx > 1_000 && absDx > absDy * 2 {
        if dx > 0 {
            fireAction(jumpToPreviousContext, state: state)
        } else {
            handleRightGesture(state: state)
        }
        return
    }

    if absDx < 600 && absDy < 20 {
        fireAction(tapControlQ, state: state)
    }
}

let callback: IOHIDReportCallback = { context, _, _, _, reportID, report, reportLength in
    if logRawReports && reportLength > 0 {
        let bytes = UnsafeBufferPointer(start: report, count: reportLength)
            .map { String(format: "%02x", $0) }
            .joined(separator: " ")
        fputs("raw reportID=\(reportID) bytes=\(bytes)\n", stderr)
        fflush(stderr)
    }

    let deviceContext = Unmanaged<DeviceContext>.fromOpaque(context!).takeUnretainedValue()
    let state = deviceContext.state

    if (reportID == 2 || (reportLength > 0 && report[0] == 0x02)), reportLength >= 3 {
        let shutterCode = report[0] == 0x02 ? report[1] : report[0]
        if shutterCode == 0xe9 || shutterCode == 0xea {
            fireShutterFocus(state: state)
        }
        return
    }

    guard (reportID == 1 || reportID == 3 || (reportLength > 0 && report[0] == 0x01)), reportLength >= 10 else {
        return
    }

    let pressed = report[1] == 0x03
    let x = Int(report[2]) | (Int(report[3]) << 8)
    let y = Int(report[4])
    let mode = report[5]
    let zoomMetric = Int(report[2])

    if looksLikeFunctionFrame(x: x, y: y, mode: mode) {
        if pressed {
            fireFunctionKey(state: state)
        }
        return
    }

    if pressed {
        if !state.gestureActive && looksLikeOkFrame(x: x, y: y, mode: mode) {
            state.begin(x: x, y: y, mode: mode, zoomMetric: zoomMetric)
            state.okKeyDown = true
            return
        }

        if !state.gestureActive {
            state.begin(x: x, y: y, mode: mode, zoomMetric: zoomMetric)
        } else {
            state.update(x: x, y: y, mode: mode, zoomMetric: zoomMetric)
        }
        return
    }

    if state.okKeyDown {
        state.okKeyDown = false
        tapControlQ()
        state.resetGesture()
        return
    }

    if state.gestureActive {
        state.update(x: x, y: y, mode: mode, zoomMetric: zoomMetric)
        classifyAndFireGesture(state: state)
        state.resetGesture()
    }
}

func registerDevice(_ device: IOHIDDevice) {
    let product = productName(device)
    guard product == "VN11" else {
        fputs("Ignoring \(product); VN11 bridge no longer manages this device.\n", stderr)
        fflush(stderr)
        return
    }

    let key = deviceKey(device)
    guard !registeredDeviceKeys.contains(key) else {
        return
    }

    let maxInputReportSize = max(intProperty(device, kIOHIDMaxInputReportSizeKey as CFString) ?? 64, 64)
    let buffer = ReportBuffer(length: maxInputReportSize)
    let deviceContext = DeviceContext(product: product)
    buffers.append(buffer)
    contexts.append(deviceContext)
    registeredDeviceKeys.insert(key)
    let contextPointer = Unmanaged.passUnretained(deviceContext).toOpaque()

    IOHIDDeviceRegisterInputReportCallback(
        device,
        buffer.pointer,
        buffer.length,
        callback,
        contextPointer
    )
    IOHIDDeviceScheduleWithRunLoop(device, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
    writeBridgeStatus(mode: "seize", device: "connected", detail: "listening to \(product)")
    fputs("Listening to \(product), maxInputReportSize=\(maxInputReportSize)\n", stderr)
    fflush(stderr)
}

let matchingCallback: IOHIDDeviceCallback = { _, _, _, device in
    registerDevice(device)
}

let removalCallback: IOHIDDeviceCallback = { _, _, _, device in
    let key = deviceKey(device)
    let product = productName(device)
    registeredDeviceKeys.remove(key)
    if registeredDeviceKeys.isEmpty {
        writeBridgeStatus(mode: "seize", device: "disconnected", detail: "\(product) removed")
    } else {
        writeBridgeStatus(mode: "seize", device: "connected", detail: "\(product) interface removed; \(registeredDeviceKeys.count) interface(s) remain")
    }
    fputs("VN11 device removed/disconnected: \(product). Waiting for reconnect.\n", stderr)
    fflush(stderr)
}

writeBridgeStatus(mode: "starting", device: "unknown", detail: "initializing IOHID manager")

let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
let matching: [String: Any] = [
    kIOHIDVendorIDKey: 1452,
    kIOHIDProductIDKey: 544,
]

IOHIDManagerSetDeviceMatching(manager, matching as CFDictionary)
IOHIDManagerRegisterDeviceMatchingCallback(manager, matchingCallback, nil)
IOHIDManagerRegisterDeviceRemovalCallback(manager, removalCallback, nil)
IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)

let seizeOpenResult = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeSeizeDevice))
guard seizeOpenResult == kIOReturnSuccess else {
    let code = iokitCodeString(seizeOpenResult)
    let permissionDenied = UInt32(bitPattern: seizeOpenResult) == 0xe00002e2
    let detail = permissionDenied ? "input_monitoring_required \(code)" : "seize_open_failed \(code)"
    writeBridgeStatus(mode: "failed", device: "unknown", detail: detail)
    fputs("Failed to open IOHIDManager with seize: \(code); exiting instead of using shared fallback.\n", stderr)
    fflush(stderr)
    exit(permissionDenied ? 3 : 2)
}

if let deviceSet = IOHIDManagerCopyDevices(manager) {
    let deviceCount = CFSetGetCount(deviceSet)
    if deviceCount > 0 {
        var rawDevices = Array<UnsafeRawPointer?>(repeating: nil, count: deviceCount)
        CFSetGetValues(deviceSet, &rawDevices)

        for rawDevice in rawDevices {
            guard let rawDevice else { continue }
            let device = unsafeBitCast(rawDevice, to: IOHIDDevice.self)
            registerDevice(device)
        }
    } else {
        writeBridgeStatus(mode: "seize", device: "missing", detail: "matched set empty")
        fputs("VN11 matched set is empty. Bridge will keep running and wait for reconnect.\n", stderr)
        fflush(stderr)
    }
} else {
    writeBridgeStatus(mode: "seize", device: "missing", detail: "copy devices returned nil")
    fputs("VN11 not found through IOHIDManager. Bridge will keep running and wait for reconnect.\n", stderr)
    fflush(stderr)
}

focusHistory.start()
fputs("VN11 bridge is running in HID seize mode. OK -> control+q, Right -> enter, Right double-click -> Slack channel, Left -> previous focused window, Up -> desktop right, Up double-click -> command+space, Down -> desktop left, Down double-click -> Terminal, Shutter -> focus Codex, ZoomIn -> Gemini, ZoomOut -> Claude, Function -> YouTube. D02 is not managed by this bridge.\n", stderr)
let keepAliveTimer = CFRunLoopTimerCreate(
    kCFAllocatorDefault,
    CFAbsoluteTimeGetCurrent() + 60,
    60,
    0,
    0,
    { _, _ in },
    nil
)
CFRunLoopAddTimer(CFRunLoopGetCurrent(), keepAliveTimer, CFRunLoopMode.defaultMode)

while true {
    CFRunLoopRunInMode(CFRunLoopMode.defaultMode, 3600, false)
}
