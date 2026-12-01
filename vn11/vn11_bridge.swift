import AppKit
import ApplicationServices
import CoreFoundation
import Darwin
import Dispatch
import Foundation
import IOKit.hid
import SystemConfiguration

setbuf(stderr, nil)
AccessoryRouter.configureRole()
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
    var lastFunctionFrame = Date.distantPast
    var hasPendingUpClick = false
    var pendingUpClickToken = 0
    var hasPendingDownClick = false
    var pendingDownClickToken = 0
    var hasPendingRightClick = false
    var pendingRightClickToken = 0
    var hasPendingFunctionClick = false
    var pendingFunctionClickToken = 0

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
let rightControlKeyCode: CGKeyCode = 62
let returnKeyCode: CGKeyCode = 36
let leftCommandKeyCode: CGKeyCode = 55
let qKeyCode: CGKeyCode = 12
let wKeyCode: CGKeyCode = 13
let spaceKeyCode: CGKeyCode = 49
let leftArrowKeyCode: CGKeyCode = 123
let rightArrowKeyCode: CGKeyCode = 124
let debounceSeconds = 0.35
let upDoubleClickSeconds = 0.38
let downDoubleClickSeconds = 0.38
let rightDoubleClickSeconds = 0.38
let functionDoubleClickSeconds = 0.38
let functionFrameDebounceSeconds = 0.12
let shutterDebounceSeconds = 0.8
let geminiDebounceSeconds = 1.0
let logRawReports = false
let bridgeDirectory = FileManager.default.currentDirectoryPath
let statusFile = "\(bridgeDirectory)/vn11_bridge.status"
let focusCodexScript = "\(bridgeDirectory)/focus_codex.sh"
let openGeminiScript = "\(bridgeDirectory)/open_gemini.sh"
let openClaudeScript = "\(bridgeDirectory)/open_claude.sh"
let openYoutubeFunctionScript = "\(bridgeDirectory)/open_youtube_function.sh"
let openSlackChannelScript = "\(bridgeDirectory)/open_slack_channel.sh"
let openReframedScript = "\(bridgeDirectory)/open_reframed.sh"
let downDeleteFlagFile = "\(bridgeDirectory)/enable_down_delete"
let okModeConfigFile = "\(NSHomeDirectory())/.config/vn11-bridge/ok_mode"
let downDeleteEnabled = ProcessInfo.processInfo.environment["VN11_ENABLE_DOWN_DELETE"] == "1" ||
    FileManager.default.fileExists(atPath: downDeleteFlagFile)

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

enum OkButtonMode: String {
    case typeless
    case codex
}

func currentOkButtonMode() -> OkButtonMode {
    guard let contents = try? String(contentsOfFile: okModeConfigFile, encoding: .utf8) else {
        return .typeless
    }

    return OkButtonMode(rawValue: contents.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) ?? .typeless
}

func tapRightControl() {
    guard let source = eventSource() else { return }

    let down = CGEvent(keyboardEventSource: source, virtualKey: rightControlKeyCode, keyDown: true)
    let up = CGEvent(keyboardEventSource: source, virtualKey: rightControlKeyCode, keyDown: false)
    down?.flags = .maskControl
    up?.flags = []
    down?.post(tap: .cghidEventTap)
    usleep(60_000)
    up?.post(tap: .cghidEventTap)

    logAction("VN11", "right_control (typeless mode)")
}

func fireOkButton() {
    switch currentOkButtonMode() {
    case .typeless:
        tapRightControl()
    case .codex:
        tapControlQ()
    }
}

func tapReturn() {
    tapKey(returnKeyCode, label: "return_or_enter")
}

// Types text as Unicode key events, one character at a time, so it lands
// literally whatever keyboard layout or input method is active.
func typeText(_ text: String, label: String) {
    guard let source = eventSource() else { return }

    for character in text {
        let units = Array(String(character).utf16)
        let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true)
        let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false)
        down?.flags = []
        up?.flags = []
        down?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
        up?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
        down?.post(tap: .cghidEventTap)
        usleep(8_000)
        up?.post(tap: .cghidEventTap)
        usleep(8_000)
    }

    logAction("VN11", label)
}

func typeCompactCommand() {
    typeText("/compact", label: "right_double_click -> type /compact")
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

func openReframed() {
    DispatchQueue.global(qos: .userInitiated).async {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: openReframedScript)

        do {
            try task.run()
            task.waitUntilExit()
        } catch {
            fputs("Failed to run open_reframed.sh: \(error)\n", stderr)
            fflush(stderr)
            return
        }

        guard task.terminationStatus == 0 else {
            fputs("open_reframed.sh exited status=\(task.terminationStatus)\n", stderr)
            fflush(stderr)
            return
        }
        logAction("VN11", "down_double_click -> open_reframed")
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

func tapCommandW() {
    guard let source = eventSource() else { return }

    let commandDown = CGEvent(keyboardEventSource: source, virtualKey: leftCommandKeyCode, keyDown: true)
    let wDown = CGEvent(keyboardEventSource: source, virtualKey: wKeyCode, keyDown: true)
    let wUp = CGEvent(keyboardEventSource: source, virtualKey: wKeyCode, keyDown: false)
    let commandUp = CGEvent(keyboardEventSource: source, virtualKey: leftCommandKeyCode, keyDown: false)

    commandDown?.flags = .maskCommand
    wDown?.flags = .maskCommand
    wUp?.flags = .maskCommand

    commandDown?.post(tap: .cghidEventTap)
    usleep(20_000)
    wDown?.post(tap: .cghidEventTap)
    usleep(60_000)
    wUp?.post(tap: .cghidEventTap)
    usleep(20_000)
    commandUp?.post(tap: .cghidEventTap)

    let timestamp = ISO8601DateFormatter().string(from: Date())
    fputs("\(timestamp) VN11 -> command+w\n", stderr)
    fflush(stderr)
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
    dispatch(.shutter)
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
    dispatch(.zoomIn)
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
    dispatch(.zoomOut)
}

// MARK: - Actions
//
// Every button resolves to one RemoteAction. dispatch() first offers it to the
// other Mac (shared/peer_link.swift); if the mouse is there, that Mac runs the
// same action from this same table and this Mac does nothing.

enum RemoteAction: String {
    case ok
    case centerTap = "center_tap"
    case left
    case right
    case rightDouble = "right_double"
    case up
    case upDouble = "up_double"
    case down
    case downDouble = "down_double"
    case shutter
    case zoomIn = "zoom_in"
    case zoomOut = "zoom_out"
    case function
    case functionDouble = "function_double"
}

func configuredAction(_ action: RemoteAction) -> String? {
    let file = ProcessInfo.processInfo.environment["WORKSTATION_VN11_BUTTON_CONF"].map { URL(fileURLWithPath: $0) }
    guard let value = AccessoryProfile.vn11.value(for: action.rawValue, at: file),
          AccessoryProfile.validAction(value) else { return nil }
    return value
}

func performLocal(_ action: RemoteAction) {
    if let override = configuredAction(action) {
        runAction(override,label:"VN11 "+action.rawValue)
        return
    }
    switch action {
    case .ok: fireOkButton()
    case .centerTap: tapControlQ()
    case .left: tapCommandW()
    case .right: tapReturn()
    case .rightDouble: typeCompactCommand()
    case .up: tapKey(45, flags: .maskCommand, label: "up_single_click -> command+n")
    case .upDouble: openChrome()
    case .down: tapKey(51, label: "backspace")
    case .downDouble: openReframed()
    case .shutter: focusCodex()
    case .zoomIn: openGemini()
    case .zoomOut: openClaude()
    case .function: tapKey(33, flags: .maskCommand, label: "function_single_click -> command+left_bracket")
    case .functionDouble: tapCommandControlReturn()
    }
}

func dispatch(_ action: RemoteAction) {
    let defaultOK = action == .ok && peerConfig.role == "sender" && configuredAction(.ok) == nil
    if defaultOK, RemoteDictation.shared.handleOK() { return }
    if AccessoryRouter.shared.forward(action.rawValue) {
        logAction("VN11", "\(action.rawValue) -> handled by the other Mac")
        return
    }
    performLocal(action)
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

func openYoutubeFromFunction() {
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

        logAction("VN11", "function_single_click -> open_youtube")
    }
}

func tapCommandControlReturn() {
    guard let source = eventSource() else { return }

    let commandDown = CGEvent(keyboardEventSource: source, virtualKey: leftCommandKeyCode, keyDown: true)
    let controlDown = CGEvent(keyboardEventSource: source, virtualKey: leftControlKeyCode, keyDown: true)
    let returnDown = CGEvent(keyboardEventSource: source, virtualKey: returnKeyCode, keyDown: true)
    let returnUp = CGEvent(keyboardEventSource: source, virtualKey: returnKeyCode, keyDown: false)
    let controlUp = CGEvent(keyboardEventSource: source, virtualKey: leftControlKeyCode, keyDown: false)
    let commandUp = CGEvent(keyboardEventSource: source, virtualKey: leftCommandKeyCode, keyDown: false)

    commandDown?.flags = .maskCommand
    controlDown?.flags = [.maskCommand, .maskControl]
    returnDown?.flags = [.maskCommand, .maskControl]
    returnUp?.flags = [.maskCommand, .maskControl]
    controlUp?.flags = .maskCommand
    commandUp?.flags = []

    commandDown?.post(tap: .cghidEventTap)
    usleep(20_000)
    controlDown?.post(tap: .cghidEventTap)
    usleep(20_000)
    returnDown?.post(tap: .cghidEventTap)
    usleep(60_000)
    returnUp?.post(tap: .cghidEventTap)
    usleep(20_000)
    controlUp?.post(tap: .cghidEventTap)
    usleep(20_000)
    commandUp?.post(tap: .cghidEventTap)

    logAction("VN11", "function_double_click -> command+control+return")
}

func handleFunctionClick(state: BridgeState) {
    let now = Date()
    guard now.timeIntervalSince(state.lastFunctionFrame) >= functionFrameDebounceSeconds else {
        return
    }

    state.lastFunctionFrame = now
    if state.hasPendingFunctionClick {
        state.hasPendingFunctionClick = false
        state.pendingFunctionClickToken += 1
        dispatch(.functionDouble)
        return
    }

    state.hasPendingFunctionClick = true
    state.pendingFunctionClickToken += 1
    let token = state.pendingFunctionClickToken

    DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + functionDoubleClickSeconds) {
        guard state.hasPendingFunctionClick && state.pendingFunctionClickToken == token else {
            return
        }

        state.hasPendingFunctionClick = false
        dispatch(.function)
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

func openChrome() {
    DispatchQueue.global(qos: .userInitiated).async {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        task.arguments = ["-b", "com.google.Chrome"]

        do {
            try task.run()
            task.waitUntilExit()
        } catch {
            fputs("Failed to open Chrome: \(error)\n", stderr)
            return
        }

        guard task.terminationStatus == 0 else {
            fputs("open Chrome exited status=\(task.terminationStatus)\n", stderr)
            return
        }
        logAction("VN11", "up_double_click -> open_chrome")
    }
}

func handleUpGesture(state: BridgeState) {
    if state.hasPendingUpClick {
        state.hasPendingUpClick = false
        state.pendingUpClickToken += 1
        dispatch(.upDouble)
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
        dispatch(.up)
    }
}

// When the cursor is active in an editable text field, Down deletes toward the cursor:
// first everything to its left, then (once the left is empty) everything to its right.
// Detection and deletion go through System Events in one osascript call: raw AX queries
// from this process return cannotComplete/noValue for Chromium/Electron apps, while
// System Events (like the desktop-switch path) reads their focused element reliably.
// Returns true if the press was consumed as a delete (i.e. a text field was focused).
let downDeleteScript = """
set editableRoles to {"AXTextArea", "AXTextField", "AXComboBox", "AXSearchField"}
tell application "System Events"
    set p to first application process whose frontmost is true
    try
        set f to value of attribute "AXFocusedUIElement" of p
        set r to value of attribute "AXRole" of f
    on error
        return "no"
    end try
    if editableRoles does not contain r then return "no"
    set leftCount to -1
    try
        set sel to value of attribute "AXSelectedTextRange" of f
        set leftCount to (item 1 of sel) - 1
    end try
    if leftCount is not 0 then
        key code 126 using {command down, shift down}
        delay 0.05
        key code 51
        return "left"
    else
        key code 125 using {command down, shift down}
        delay 0.05
        key code 51
        return "right"
    end if
end tell
"""

func tryDeleteAroundCursor() -> Bool {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    task.arguments = ["-e", downDeleteScript]
    let stdout = Pipe()
    let stderrPipe = Pipe()
    task.standardOutput = stdout
    task.standardError = stderrPipe

    do {
        try task.run()
    } catch {
        fputs("Failed to run down-delete osascript: \(error)\n", stderr)
        fflush(stderr)
        return false
    }

    let deadline = Date().addingTimeInterval(3.0)
    while task.isRunning && Date() < deadline {
        usleep(50_000)
    }
    if task.isRunning {
        task.terminate()
        fputs("down-delete osascript timed out\n", stderr)
        fflush(stderr)
        return false
    }

    let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
    if !errData.isEmpty, let errText = String(data: errData, encoding: .utf8), !errText.isEmpty {
        fputs("down-delete osascript stderr: \(errText)", stderr)
        fflush(stderr)
    }

    let data = stdout.fileHandleForReading.readDataToEndOfFile()
    let out = String(data: data, encoding: .utf8)?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

    switch out {
    case "left":
        logAction("VN11", "delete_left_of_cursor")
        return true
    case "right":
        logAction("VN11", "delete_right_of_cursor")
        return true
    default:
        return false
    }
}

func handleDownGesture(state: BridgeState) {
    if state.hasPendingDownClick {
        state.hasPendingDownClick = false
        state.pendingDownClickToken += 1
        dispatch(.downDouble)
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
        dispatch(.down)
    }
}

func handleRightGesture(state: BridgeState) {
    if state.hasPendingRightClick {
        state.hasPendingRightClick = false
        state.pendingRightClickToken += 1
        dispatch(.rightDouble)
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
        dispatch(.right)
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
            fireAction({ dispatch(.left) }, state: state)
        } else {
            handleRightGesture(state: state)
        }
        return
    }

    if absDx < 600 && absDy < 20 {
        fireAction({ dispatch(.centerTap) }, state: state)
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
            handleFunctionClick(state: state)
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
        dispatch(.ok)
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

// MARK: - Peer link (one remote, two Macs)

if CommandLine.arguments.dropFirst().first == "--check-binding" {
    guard CommandLine.arguments.count == 3, let key = RemoteAction(rawValue: CommandLine.arguments[2]) else { exit(64) }
    print(configuredAction(key) ?? "default:" + key.rawValue)
    exit(0)
}

// Starbase owns its microphone. Even an older paired sender must not
// open a remote draft or insert a transcript into its focused application.
if peerConfig.role == "receiver" && peerConfig.accessoriesOnly,
   (SCDynamicStoreCopyLocalHostName(nil) as String?)?.lowercased() == "marina" {
    let receiver = DictationReceiver()
    peerDictationProvider = { body in DispatchQueue.main.sync { receiver.handle(body) } }
}

peerLinkStart { name, _ in
    guard let action = RemoteAction(rawValue: name) else {
        fputs("Peer sent unknown button '\(name)'\n", stderr)
        return
    }
    performLocal(action)
}

AccessoryRouter.shared.start()

// The Mac without the remote runs this same binary as a receiver. It never
// opens HID, so it needs no Input Monitoring and cannot take the remote away
// from the Mac it is paired with.
if peerConfig.role == "receiver" {
    writeBridgeStatus(mode: "peer-receiver", device: "none", detail: "running actions forwarded by the other Mac")
    fputs("VN11 bridge is running as a peer receiver (no HID).\n", stderr)
    let receiverApp = NSApplication.shared
    receiverApp.setActivationPolicy(.accessory)
    receiverApp.run()
    exit(0)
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
    let code = "0x\(String(seizeOpenResult, radix: 16))"
    writeBridgeStatus(mode: "failed", device: "unknown", detail: "seize_open_failed \(code)")
    fputs("Failed to open IOHIDManager with seize: \(code); exiting instead of using shared fallback.\n", stderr)
    fflush(stderr)
    exit(2)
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

let downDeleteStatus = downDeleteEnabled ? "enabled" : "disabled"
fputs("VN11 bridge is running in HID seize mode. OK -> configurable (Typeless: right control, Codex: control+q), Right -> enter, Right double-click -> type /compact, Left -> command+w, Up -> desktop right, Up double-click -> command+space, Down -> desktop left, Down double-click -> Reframed recording chooser, Down text-delete -> \(downDeleteStatus), Shutter -> focus Codex, ZoomIn -> Gemini, ZoomOut -> Claude, Function single-click -> YouTube, Function double-click -> command+control+return. D02 is not managed by this bridge.\n", stderr)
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

let application = NSApplication.shared
application.setActivationPolicy(.accessory)
application.run()
