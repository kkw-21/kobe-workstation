// Kobe Workstation menu: one menu-bar item to manage the cross-Mac link.
//
// The same app runs on both Macs and adapts to the role in peer.conf:
//   receiver  manages LovelyRemoteReceiver and MouseBridge (LaunchAgents)
//   sender    manages the VN11 bridge (its own scripts) and MouseBridge, and
//             shows whether the other Mac answers and which Mac has the mouse
//
// Compiled together with shared/peer_link.swift so the sender can ping the
// receiver with the same signed packets the bridges use.

import AppKit
import Foundation
import IOKit.hid

let home = NSHomeDirectory()
let installDir = "\(home)/Library/Application Support/KobeWorkstation"
let configDir = "\(home)/.config/kobe-workstation"
let launchAgentsDir = "\(home)/Library/LaunchAgents"
let launchDomain = "gui/\(getuid())"
let receiverLabel = "com.kobe.workstation.receiver"
let mouseLabel = "com.kobe.workstation.mouse"
let okModePath = "\(home)/.config/vn11-bridge/ok_mode"

var vn11Dir: String {
    let saved = (try? String(contentsOfFile: "\(home)/.config/vn11-bridge/workdir", encoding: .utf8))?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return saved.isEmpty ? "\(home)/Library/Application Support/VN11Bridge" : saved
}

@discardableResult
func shell(_ command: String) -> String {
    let task = Process()
    let pipe = Pipe()
    task.executableURL = URL(fileURLWithPath: "/bin/zsh")
    task.arguments = ["-c", command]
    task.standardOutput = pipe
    task.standardError = pipe
    do { try task.run() } catch { return "" }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    task.waitUntilExit()
    return String(decoding: data, as: UTF8.self)
}

func quoted(_ path: String) -> String {
    "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

/// Asked every few seconds, so it reads the process table itself and starts
/// no shell. The kernel keeps the first 16 characters of a name, as pgrep sees.
func isRunning(_ processName: String) -> Bool {
    var name = [CChar](repeating: 0, count: 64)
    func matches(_ pid: pid_t) -> Bool {
        guard proc_name(pid, &name, UInt32(name.count)) > 0 else { return false }
        let found = String(cString: name)
        return found == processName || found == String(processName.prefix(16))
    }
    // A bridge keeps its process for days: look at the one found last time
    // before reading the whole table.
    runningLock.lock()
    let last = runningPIDs[processName]
    runningLock.unlock()
    if let last, matches(last) { return true }
    var pids = [pid_t](repeating: 0, count: 8192)
    let count = Int(proc_listallpids(&pids, Int32(MemoryLayout<pid_t>.size * pids.count)))
    let found = count > 0 ? pids.prefix(count).first { $0 > 0 && matches($0) } : nil
    runningLock.lock()
    runningPIDs[processName] = found
    runningLock.unlock()
    return found != nil
}
private let runningLock = NSLock()
nonisolated(unsafe) private var runningPIDs: [String: pid_t] = [:]

/// The last few kilobytes of a log, as lines.
func tailLines(_ path: String, bytes: UInt64 = 8192) -> [String] {
    guard let handle = FileHandle(forReadingAtPath: path) else { return [] }
    defer { try? handle.close() }
    let size = (try? handle.seekToEnd()) ?? 0
    try? handle.seek(toOffset: size > bytes ? size - bytes : 0)
    let data = (try? handle.readToEnd()) ?? Data()
    return String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
}

func localTime(fromLogLine line: String) -> String? {
    guard let stamp = line.split(separator: " ").first,
          let date = ISO8601DateFormatter().date(from: String(stamp)) else { return nil }
    let formatter = DateFormatter()
    formatter.dateFormat = Calendar.current.isDateInToday(date) ? "HH:mm:ss" : "MMM d HH:mm"
    return formatter.string(from: date)
}

// MARK: - Status

/// What one Mac knows about itself. Each menu builds its own and sends it to
/// the other, so both menus can show both Macs.
struct MacState {
    var name = ""
    var role = ""
    var keyboard = ""           // physically connected keyboard, "" if none
    var mouse = ""              // physically connected mouse, "" if none
    var mouseBridge = "none"    // none | stopped | perm | ok
    var remote = "stopped"      // sender: ok | nodevice | stopped; receiver: ok | stopped
    var idleMs = 0              // how long ago this Mac's pointer moved
    var lastPress = ""          // receiver: last press that arrived
    var version = ""            // commit this install was built from; a menu that sends one also answers "desk"

    private static let allowed = CharacterSet.alphanumerics

    var encoded: String {
        let fields = [("n", name), ("r", role), ("k", keyboard), ("m", mouse), ("b", mouseBridge),
                      ("v", remote), ("i", String(idleMs)), ("l", lastPress), ("ver", String(version.prefix(12)))]
        return fields.map { "\($0)=\($1.addingPercentEncoding(withAllowedCharacters: MacState.allowed) ?? "")" }
            .joined(separator: "&")
    }

    init() {}

    init?(encoded: String) {
        var values: [String: String] = [:]
        for pair in encoded.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            values[String(parts[0])] = String(parts[1]).removingPercentEncoding ?? ""
        }
        guard let name = values["n"], let role = values["r"] else { return nil }
        self.name = name
        self.role = role
        keyboard = values["k"] ?? ""
        mouse = values["m"] ?? ""
        mouseBridge = values["b"] ?? "none"
        remote = values["v"] ?? "stopped"
        idleMs = Int(values["i"] ?? "") ?? 0
        lastPress = values["l"] ?? ""
        version = values["ver"] ?? ""
    }
}

struct Status {
    var local = MacState()
    var peer: MacState?         // nil = the other Mac's menu has not reported
    var peerAgeMs = 0           // how old that report is
    var rttMs: Int?             // sender only: round trip of the last exchange

    var healthy: Bool {
        local.remote != "stopped" && local.mouseBridge != "stopped" && local.mouseBridge != "perm"
    }

    /// True when the pointer is on this Mac, nil when the other Mac is unknown.
    var pointerHere: Bool? {
        guard let peer else { return nil }
        return !peerPointerIsThere(localIdleMs: local.idleMs, peerIdleMs: peer.idleMs + peerAgeMs)
    }
}

let role = peerConfig.role
let isSender = role == "sender"

/// Keyboards and mice physically connected to this Mac (Bluetooth or USB).
/// Devices that only appear through Universal Control are not listed here.
func externalDevices() -> (keyboard: String, mouse: String) {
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

func gatherLocal() -> MacState {
    var state = MacState()
    state.name = Host.current().localizedName ?? "This Mac"
    state.role = role
    (state.keyboard, state.mouse) = externalDevices()
    state.idleMs = PeerPointer.shared.idleMs
    state.version = installedVersion()

    if FileManager.default.fileExists(atPath: "\(launchAgentsDir)/\(mouseLabel).plist") {
        state.mouseBridge = isRunning("MouseBridge") ? "ok" : "stopped"
        if state.mouseBridge == "ok" {
            for line in tailLines("\(installDir)/mouse.log") {
                if line.contains("watching for placeholder") || line.contains("mouse: ready") { state.mouseBridge = "ok" }
                if line.contains("cannot watch the keyboard") { state.mouseBridge = "perm" }
            }
        }
    }

    if isSender {
        var fields: [String: String] = [:]
        let contents = (try? String(contentsOfFile: "\(vn11Dir)/vn11_bridge.status", encoding: .utf8)) ?? ""
        for line in contents.split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1).map(String.init)
            if parts.count == 2 { fields[parts[0]] = parts[1] }
        }
        if !isRunning("VN11BridgeRuntime") {
            state.remote = "stopped"
        } else {
            state.remote = fields["mode"] == "seize" && fields["device"] == "connected" ? "ok" : "nodevice"
        }
    } else {
        state.remote = isRunning("LovelyRemoteReceiver") ? "ok" : "stopped"
        if let line = tailLines("\(installDir)/receiver.log").last(where: { $0.contains("peer: executing ") }),
           let time = localTime(fromLogLine: line),
           let button = line.components(separatedBy: "peer: executing ").last {
            state.lastPress = "\(button) at \(time)"
        }
    }
    return state
}

/// The receiver's menu keeps its latest status here for the listener thread,
/// and the listener leaves the sender's latest report here.
let exchangeLock = NSLock()
nonisolated(unsafe) var localEncoded = "-"
nonisolated(unsafe) var peerReport: (text: String, at: Date)?

func gatherStatus() -> Status {
    var status = Status()
    status.local = gatherLocal()
    if isSender {
        let started = Date()
        if let reply = PeerSender.shared.request(type: "stat", body: status.local.encoded),
           let peer = MacState(encoded: reply) {
            status.peer = peer
            status.rttMs = Int(Date().timeIntervalSince(started) * 1000)
        }
    } else {
        exchangeLock.lock()
        localEncoded = status.local.encoded
        let report = peerReport
        exchangeLock.unlock()
        // The sender reports every few seconds; older than that means it stopped.
        if let report, Date().timeIntervalSince(report.at) < 12, let peer = MacState(encoded: report.text) {
            status.peer = peer
            status.peerAgeMs = Int(Date().timeIntervalSince(report.at) * 1000)
        }
    }
    return status
}

// MARK: - Status panel

func text(_ string: String, size: CGFloat = 12, weight: NSFont.Weight = .regular,
          color: NSColor = .labelColor) -> NSTextField {
    let field = NSTextField(labelWithString: string)
    field.font = .systemFont(ofSize: size, weight: weight)
    field.textColor = color
    field.lineBreakMode = .byTruncatingTail
    field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    return field
}

func symbol(_ name: String, color: NSColor, size: CGFloat = 13) -> NSImageView {
    let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: size, weight: .medium))
    let view = NSImageView(image: image ?? NSImage())
    view.contentTintColor = color
    view.setContentHuggingPriority(.required, for: .horizontal)
    return view
}

/// A rounded, filled background that sizes itself to its content.
final class RoundedView: NSView {
    private let fill: NSColor
    private let radius: CGFloat

    init(content: NSView, fill: NSColor, radius: CGFloat, inset: NSSize) {
        self.fill = fill
        self.radius = radius
        super.init(frame: .zero)
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset.width),
            content.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -inset.width),
            content.topAnchor.constraint(equalTo: topAnchor, constant: inset.height),
            content.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -inset.height),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func draw(_ dirtyRect: NSRect) {
        fill.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
    }
}

func badge(_ string: String, color: NSColor) -> NSView {
    let label = text(string, size: 9, weight: .bold, color: color)
    label.setContentCompressionResistancePriority(.required, for: .horizontal)
    let view = RoundedView(content: label, fill: color.withAlphaComponent(0.18), radius: 4,
                           inset: NSSize(width: 5, height: 1.5))
    view.setContentHuggingPriority(.required, for: .horizontal)
    view.setContentCompressionResistancePriority(.required, for: .horizontal)
    return view
}

func row(_ views: [NSView], spacing: CGFloat = 6) -> NSStackView {
    let stack = NSStackView(views: views)
    stack.orientation = .horizontal
    stack.alignment = .centerY
    stack.spacing = spacing
    return stack
}

enum Level {
    case good, warn, bad, idle

    var color: NSColor {
        switch self {
        case .good: return .systemGreen
        case .warn: return .systemOrange
        case .bad: return .systemRed
        case .idle: return .tertiaryLabelColor
        }
    }
}

/// One feature line inside a Mac's card: icon, name, what it is doing, dot.
func featureRow(icon: String, name: String, value: String, level: Level) -> NSView {
    let title = text(name, size: 12, weight: .medium)
    title.setContentCompressionResistancePriority(.required, for: .horizontal)
    title.widthAnchor.constraint(equalToConstant: 62).isActive = true
    let detail = text(value, size: 12, color: level == .idle ? .tertiaryLabelColor : .secondaryLabelColor)
    detail.toolTip = value
    let spacer = NSView()
    spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
    return row([tile(icon, color: level == .idle ? .secondaryLabelColor : level.color), title, detail, spacer,
                symbol("circle.fill", color: level.color, size: 6)], spacing: 8)
}

/// A symbol on a soft rounded square of its own colour.
func tile(_ icon: String, color: NSColor, side: CGFloat = 24, size: CGFloat = 12) -> NSView {
    let glyph = symbol(icon, color: color, size: size)
    let view = RoundedView(content: glyph, fill: color.withAlphaComponent(0.16), radius: side * 0.28,
                           inset: NSSize(width: 2, height: 2))
    view.widthAnchor.constraint(equalToConstant: side).isActive = true
    view.heightAnchor.constraint(equalToConstant: side).isActive = true
    return view
}

/// Text on a soft capsule of its own colour.
func pill(_ string: String, color: NSColor, icon: String? = nil) -> NSView {
    let label = text(string, size: 11, weight: .semibold, color: color)
    label.setContentCompressionResistancePriority(.required, for: .horizontal)
    let content = row((icon.map { [symbol($0, color: color, size: 10)] } ?? []) + [label], spacing: 4)
    let view = RoundedView(content: content, fill: color.withAlphaComponent(0.16), radius: 10,
                           inset: NSSize(width: 9, height: 3))
    view.setContentHuggingPriority(.required, for: .horizontal)
    return view
}

func card(_ rows: [NSView]) -> NSView {
    let stack = NSStackView(views: rows)
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 7
    for view in rows { view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
    return RoundedView(content: stack, fill: NSColor.labelColor.withAlphaComponent(0.06), radius: 12,
                       inset: NSSize(width: 12, height: 11))
}

func bridgeSuffix(_ bridge: String) -> (String, Level) {
    switch bridge {
    case "ok": return ("buttons on", .good)
    case "perm": return ("needs Accessibility", .warn)
    case "stopped": return ("bridge stopped", .bad)
    default: return ("bridge not installed", .warn)
    }
}

/// The card for one Mac. `other` is the other Mac's state when known, used to
/// say where a shared keyboard or mouse comes from.
func macCard(_ state: MacState?, fallbackName: String, fallbackRole: String, isThisMac: Bool,
             hasPointer: Bool?, other: MacState?) -> NSView {
    let roleName = (state?.role ?? fallbackRole).uppercased()
    let laptop = tile("laptopcomputer", color: state == nil ? .secondaryLabelColor : .controlAccentColor)
    let title = text(state?.name ?? fallbackName, size: 13, weight: .semibold)
    title.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
    var header: [NSView] = [laptop, title]
    if !roleName.isEmpty { header.append(badge(roleName, color: .systemPurple)) }
    if isThisMac { header.append(badge("THIS MAC", color: .systemBlue)) }
    if hasPointer == true {
        let pointer = symbol("cursorarrow", color: .controlAccentColor, size: 12)
        pointer.toolTip = "The pointer is on this Mac"
        header.append(pointer)
    }
    let spacer = NSView()
    spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
    header.append(spacer)

    guard let state else {
        header.append(pill("No report", color: .systemOrange))
        let hint = text("Install the menu on that Mac: ./setup_menu.sh",
                        size: 11, color: .secondaryLabelColor)
        hint.lineBreakMode = .byWordWrapping
        hint.maximumNumberOfLines = 2
        hint.preferredMaxLayoutWidth = 392
        return card([row(header, spacing: 8), hint])
    }
    header.append(pill("Online", color: .systemGreen))

    let keyboard: NSView
    if !state.keyboard.isEmpty {
        keyboard = featureRow(icon: "keyboard", name: "Keyboard", value: "\(state.keyboard) connected", level: .good)
    } else if let other, !other.keyboard.isEmpty {
        keyboard = featureRow(icon: "keyboard", name: "Keyboard",
                              value: "\(other.keyboard) via Universal Control", level: .good)
    } else {
        keyboard = featureRow(icon: "keyboard", name: "Keyboard", value: "not paired here", level: .idle)
    }

    let (suffix, bridgeLevel) = bridgeSuffix(state.mouseBridge)
    let mouse: NSView
    if !state.mouse.isEmpty {
        mouse = featureRow(icon: "computermouse", name: "Mouse",
                           value: "\(state.mouse) connected · \(suffix)", level: bridgeLevel)
    } else if let other, !other.mouse.isEmpty {
        mouse = featureRow(icon: "computermouse", name: "Mouse",
                           value: "\(other.mouse) via Universal Control · \(suffix)", level: bridgeLevel)
    } else {
        mouse = featureRow(icon: "computermouse", name: "Mouse", value: "not paired here · \(suffix)",
                           level: bridgeLevel == .good ? .idle : bridgeLevel)
    }

    let remote: NSView
    switch (state.role, state.remote) {
    case ("sender", "ok"):
        remote = featureRow(icon: "av.remote", name: "Remote", value: "VN11 connected · bridge on", level: .good)
    case ("sender", "nodevice"):
        remote = featureRow(icon: "av.remote", name: "Remote", value: "bridge on · VN11 not connected", level: .warn)
    case ("sender", _):
        remote = featureRow(icon: "av.remote", name: "Remote", value: "VN11 bridge stopped", level: .bad)
    case (_, "ok"):
        let last = state.lastPress.isEmpty ? "no presses yet" : "last: \(state.lastPress)"
        remote = featureRow(icon: "av.remote", name: "Remote", value: "receiving · \(last)", level: .good)
    default:
        remote = featureRow(icon: "av.remote", name: "Remote", value: "receiver stopped", level: .bad)
    }

    return card([row(header, spacing: 8), keyboard, mouse, remote])
}

/// The lines between the two cards: is the sender reaching the receiver.
func linkRow(_ status: Status) -> NSView {
    let level: Level
    var headline: String
    let receiver = isSender ? status.peer : status.local
    var detail = (receiver?.lastPress).flatMap { $0.isEmpty ? nil : "Last press delivered: \($0)" }
    if status.peer != nil {
        level = .good
        headline = "Sender → Receiver  ·  linked"
        if let rtt = status.rttMs { headline += "  ·  \(rtt) ms" }
        if detail == nil { detail = "No presses delivered yet" }
    } else if isSender {
        level = .bad
        headline = "Sender → Receiver  ·  no answer"
        detail = "The other Mac is asleep, off the network, or has no menu installed"
    } else {
        level = .warn
        headline = "Sender → Receiver  ·  no status from the sender"
    }
    var lines: [NSView] = [text(headline, size: 11, weight: .semibold, color: .secondaryLabelColor)]
    if let detail { lines.append(text(detail, size: 11, color: .tertiaryLabelColor)) }
    let column = NSStackView(views: lines)
    column.orientation = .vertical
    column.alignment = .leading
    column.spacing = 1
    let spacer = NSView()
    spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
    let line = row([tile("arrow.down", color: level.color), column, spacer], spacing: 8)
    line.edgeInsets = NSEdgeInsets(top: 1, left: 12, bottom: 1, right: 12)
    return line
}

final class StatusPanel: NSView {
    private let stack = NSStackView()
    private let width: CGFloat = 430

    override init(frame: NSRect) {
        super.init(frame: frame)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 10, bottom: 8, right: 10)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            widthAnchor.constraint(equalToConstant: width),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func update(_ status: Status, busy: String?) {
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }

        let localCard = macCard(status.local, fallbackName: "", fallbackRole: role, isThisMac: true,
                                hasPointer: status.pointerHere, other: status.peer)
        let peerCard = macCard(status.peer,
                               fallbackName: isSender ? peerConfig.peerHost : "Other Mac",
                               fallbackRole: isSender ? "receiver" : "sender", isThisMac: false,
                               hasPointer: status.pointerHere.map { !$0 }, other: status.local)
        // Sender on top, receiver below, so the arrow reads in the direction presses travel.
        var views = isSender ? [localCard, linkRow(status), peerCard] : [peerCard, linkRow(status), localCard]
        let overall: NSView
        if let busy {
            overall = pill(busy, color: .systemOrange, icon: "arrow.triangle.2.circlepath")
        } else if !status.healthy {
            overall = pill("Needs attention", color: .systemOrange, icon: "exclamationmark.triangle.fill")
        } else if status.peer == nil {
            overall = pill("Other Mac not reporting", color: .systemOrange, icon: "wifi.slash")
        } else {
            overall = pill("All systems on", color: .systemGreen, icon: "checkmark.circle.fill")
        }
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let header = row([text("Workstation", size: 15, weight: .bold), spacer, overall])
        header.edgeInsets = NSEdgeInsets(top: 2, left: 4, bottom: 2, right: 2)
        views.insert(header, at: 0)
        for view in views {
            stack.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -20).isActive = true
        }
        layoutSubtreeIfNeeded()
        setFrameSize(NSSize(width: width, height: fittingSize.height))
    }
}

// MARK: - Menu

/// The menu-bar icon: a desktop display with a laptop beside it.
func workstationIcon(pointSize: CGFloat = 15) -> NSImage? {
    let names = ["desktopcomputer.and.macbook", "display.2", "desktopcomputer"]
    let image = names.lazy.compactMap {
        NSImage(systemSymbolName: $0, accessibilityDescription: "Kobe Workstation")
    }.first?.withSymbolConfiguration(.init(pointSize: pointSize, weight: .medium))
    image?.isTemplate = true
    return image
}

func menuSymbol(_ name: String) -> NSImage? {
    NSImage(systemSymbolName: name, accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: 13, weight: .regular))
}

func sectionHeader(_ title: String) -> NSMenuItem {
    if #available(macOS 14.0, *) { return .sectionHeader(title: title) }
    let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
    item.isEnabled = false
    return item
}

final class ActionItem: NSMenuItem {
    private var handler: (() -> Void)?

    convenience init(_ title: String, icon: String? = nil, handler: @escaping () -> Void) {
        self.init(title: title, action: #selector(fire), keyEquivalent: "")
        self.handler = handler
        target = self
        image = icon.flatMap(menuSymbol)
    }

    @objc private func fire() { handler?() }
}

/// A button that can sit inside a menu: clicking it does not close the menu,
/// so several can be tried one after another.
final class ActionButton: NSButton {
    private var handler: (() -> Void)?

    convenience init(_ title: String, handler: @escaping () -> Void) {
        self.init(title: title, target: nil, action: #selector(fire))
        self.handler = handler
        target = self
        bezelStyle = .rounded
        controlSize = .small
        font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        alignment = .left
    }

    @objc private func fire() { handler?() }
}

/// The haptic patterns an MX Master 4 can play (the same list as
/// hidppPulseNames in mouse/hidpp.swift, which this app does not build with).
let vibrationNames: [(pattern: Int, name: String)] = [
    (0, "Sharp state change"), (1, "Damp state change"), (2, "Sharp collision"), (3, "Damp collision"),
    (4, "Subtle collision"), (5, "Happy alert"), (6, "Angry alert"), (7, "Completed"),
    (8, "Square"), (9, "Wave"), (10, "Firework"), (11, "Mad"),
    (12, "Knock"), (13, "Jingle"), (14, "Ringing"), (27, "Whisper collision"),
]

func infoItem(_ title: String) -> NSMenuItem {
    let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
    item.isEnabled = false
    return item
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let menu = NSMenu()
    private let workQueue = DispatchQueue(label: "kobe-workstation.menu.work")
    private var status = Status()
    private var busy: String?
    private let panel = StatusPanel(frame: .zero)
    private let panelItem = NSMenuItem()
    private let badgeDot = NSView()

    private var boardSpaceObserver: NSObjectProtocol?
    func applicationDidFinishLaunching(_ notification: Notification) {
        if isSender { boardSpaceObserver = BoardSpaceInbox.listen() }
        // The two menus exchange status on their own port, beside the bridges.
        peerChannel = 2
        PeerPointer.shared.start()
        peerStatusProvider = {
            exchangeLock.lock()
            defer { exchangeLock.unlock() }
            return localEncoded
        }
        peerStatusReceived = { text in
            if text.hasPrefix("select-space:") {
                let parts = text.split(separator: ":").map(String.init)
                guard peerConfig.role == "receiver", parts.count == 3, UUID(uuidString: parts[1]) != nil else { return }
                let deadline = ProcessInfo.processInfo.systemUptime + 1
                DispatchQueue.main.async {
                    guard ProcessInfo.processInfo.systemUptime <= deadline else { return }
                    _ = selectDesktop(parts[1], parts[2])
                }
                return
            }
            exchangeLock.lock()
            peerReport = (text, Date())
            exchangeLock.unlock()
        }
        peerDesktopAction = { peerConfig.role == "receiver" ? handlePeerDesktopAction($0) : "invalid" }
        peerNotchProvider = receivePeerNotch
        peerDeskProvider = { deskEncoded() }
        usageStart()
        peerLinkStart { _, _ in }
        panelItem.view = panel
        menu.delegate = self
        menu.autoenablesItems = false
        statusItem.menu = menu
        render()
        refresh()
        // .common keeps the panel updating while the menu is open.
        let timer = Timer(timeInterval: 3, repeats: true) { [weak self] _ in self?.refresh() }
        RunLoop.main.add(timer, forMode: .common)
    }

    private func refresh() {
        deskRefresh()
        workQueue.async { [weak self] in
            let fresh = gatherStatus()
            if isSender { deskReport(askPeer: fresh.peer?.version.isEmpty == false) }
            DispatchQueue.main.async {
                self?.status = fresh
                self?.render()
            }
        }
    }

    /// Runs a shell command off the main thread, then refreshes.
    private func run(_ what: String, _ command: String) {
        busy = what
        render()
        workQueue.async { [weak self] in
            shell(command)
            // Give launchd a moment to bring the process up before re-reading.
            Thread.sleep(forTimeInterval: 1)
            let fresh = gatherStatus()
            DispatchQueue.main.async {
                self?.busy = nil
                self?.status = fresh
                self?.render()
            }
        }
    }

    private func render() {
        statusItem.button?.image = workstationIcon()
        // The icon itself never changes; a small dot on its corner carries the state.
        if let button = statusItem.button {
            if badgeDot.superview == nil {
                badgeDot.wantsLayer = true
                badgeDot.layer?.cornerRadius = 3
                button.addSubview(badgeDot)
            }
            badgeDot.frame = NSRect(x: button.bounds.maxX - 9, y: button.bounds.maxY - 10, width: 6, height: 6)
            badgeDot.isHidden = busy == nil && status.healthy
            badgeDot.layer?.backgroundColor = (busy != nil || status.healthy ? NSColor.systemOrange : .systemRed).cgColor
        }
        statusItem.button?.toolTip = "Kobe Workstation - \(busy ?? (status.healthy ? "running" : "needs attention"))"
        // The panel is rebuilt only while someone can see it; opening the menu
        // rebuilds it first (menuNeedsUpdate).
        if menuOpen { panel.update(status, busy: busy) }
        // What the panel shows, as text, for checking from a terminal.
        let peerLine = status.peer.map { "peer \($0.encoded) age_ms=\(status.peerAgeMs)" } ?? "peer none"
        let rttLine = status.rttMs.map { "rtt_ms=\($0)" } ?? "rtt_ms=-"
        try? "local \(status.local.encoded)\n\(peerLine)\n\(rttLine)\n"
            .write(toFile: "\(installDir)/menu.status", atomically: true, encoding: .utf8)
    }

    private var menuOpen = false
    func menuWillOpen(_ menu: NSMenu) { if menu === self.menu { menuOpen = true } }
    func menuDidClose(_ menu: NSMenu) { if menu === self.menu { menuOpen = false } }

    func menuNeedsUpdate(_ menu: NSMenu) {
        panel.update(status, busy: busy)
        menu.removeAllItems()
        menu.addItem(panelItem)
        menu.addItem(.separator())

        menu.addItem(sectionHeader("Controls"))
        menu.addItem(ActionItem("Restart Everything", icon: "arrow.clockwise") { [weak self] in self?.restartAll() })
        menu.addItem(submenu(isSender ? "VN11 Remote Bridge" : "Remote Receiver", icon: "av.remote", [
            ActionItem("Restart", icon: "arrow.clockwise") { [weak self] in self?.remote("restart") },
            ActionItem("Start", icon: "play") { [weak self] in self?.remote("start") },
            ActionItem("Stop", icon: "stop") { [weak self] in self?.remote("stop") },
        ]))
        if status.local.mouseBridge != "none" {
            menu.addItem(submenu("Mouse Bridge", icon: "computermouse", [
                ActionItem("Restart", icon: "arrow.clockwise") { [weak self] in
                    self?.service(mouseLabel, "restart", name: "mouse bridge") },
                ActionItem("Start", icon: "play") { [weak self] in
                    self?.service(mouseLabel, "start", name: "mouse bridge") },
                ActionItem("Stop", icon: "stop") { [weak self] in
                    self?.service(mouseLabel, "stop", name: "mouse bridge") },
            ]))
        }

        menu.addItem(.separator())
        menu.addItem(sectionHeader("Configure"))
        menu.addItem(mouseButtonsMenu())
        if status.local.mouseBridge != "none" { menu.addItem(vibrationsMenu()) }
        menu.addItem(okModeMenu())

        menu.addItem(.separator())
        menu.addItem(sectionHeader("Open"))
        menu.addItem(submenu("Logs", icon: "doc.text", logItems()))
        menu.addItem(ActionItem("Accessibility Settings", icon: "accessibility") {
            open(url: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
        })
        if isSender {
            menu.addItem(ActionItem("Bluetooth Settings", icon: "dot.radiowaves.left.and.right") {
                open(url: "x-apple.systempreferences:com.apple.BluetoothSettings")
            })
        }
        menu.addItem(ActionItem("Config Folder", icon: "folder") { open(path: configDir) })
        menu.addItem(ActionItem("Install Folder", icon: "shippingbox") { open(path: installDir) })

        menu.addItem(.separator())
        menu.addItem(ActionItem("Quit Menu (bridges keep running)", icon: "power") { NSApp.terminate(nil) })
    }

    // MARK: Submenus

    private func submenu(_ title: String, icon: String, _ items: [NSMenuItem]) -> NSMenuItem {
        let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        parent.image = menuSymbol(icon)
        let child = NSMenu()
        child.autoenablesItems = false
        items.forEach(child.addItem)
        parent.submenu = child
        return parent
    }

    private func mouseButtonsMenu() -> NSMenuItem {
        let path = "\(configDir)/mouse.conf"
        var items: [NSMenuItem] = []
        let contents = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
        for rawLine in contents.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.hasPrefix("#"), let eq = line.firstIndex(of: "=") else { continue }
            let name = line[..<eq].trimmingCharacters(in: .whitespaces)
            // "<button> = <action>", or the older "<button> = <placeholder> -> <action>".
            var action = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if let arrow = action.range(of: "->") {
                action = action[arrow.upperBound...].trimmingCharacters(in: .whitespaces)
            }
            items.append(infoItem("\(name)  ->  \(action)"))
        }
        if items.isEmpty { items.append(infoItem("No buttons configured")) }
        items.append(.separator())
        items.append(ActionItem("Edit Buttons...", icon: "pencil") { open(path: path, asText: true) })
        return submenu("Mouse Buttons", icon: "cursorarrow.click.2", items)
    }

    /// A grid of buttons, one per haptic pattern, to feel them side by side
    /// and choose which goes with which screen (pulse.here.builtin and the
    /// rest in mouse.conf). The menu stays open while they are clicked.
    private func vibrationsMenu() -> NSMenuItem {
        let columns = 2
        let buttons = vibrationNames.map { pattern, name in
            ActionButton("\(pattern)   \(name)") { [weak self] in
                self?.workQueue.async { shell("\(quoted("\(installDir)/MouseBridge")) --pulse \(pattern)") }
            }
        }
        let rows = stride(from: 0, to: buttons.count, by: columns).map { Array(buttons[$0..<min($0 + columns, buttons.count)]) }
        let grid = NSGridView(views: rows)
        grid.rowSpacing = 4
        grid.columnSpacing = 6
        for button in buttons { button.widthAnchor.constraint(equalToConstant: 170).isActive = true }
        grid.translatesAutoresizingMaskIntoConstraints = false
        let size = grid.fittingSize
        let container = NSView(frame: NSRect(x: 0, y: 0, width: size.width + 24, height: size.height + 16))
        container.addSubview(grid)
        NSLayoutConstraint.activate([
            grid.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            grid.centerYAnchor.constraint(equalTo: container.centerYAnchor),
        ])
        let gridItem = NSMenuItem()
        gridItem.view = container
        return submenu("Try Vibrations", icon: "waveform", [
            infoItem("Click a pattern to feel it on the mouse"),
            gridItem,
        ])
    }

    private func okModeMenu() -> NSMenuItem {
        let saved = (try? String(contentsOfFile: okModePath, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let current = saved == "codex" ? "codex" : "typeless"
        let items = [("typeless", "Typeless - Right Control"), ("codex", "Codex - Control + Q")].map { mode, title in
            let item = ActionItem(title) {
                try? FileManager.default.createDirectory(
                    atPath: (okModePath as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
                try? "\(mode)\n".write(toFile: okModePath, atomically: true, encoding: .utf8)
            }
            item.state = mode == current ? .on : .off
            return item
        }
        return submenu("OK Button Mode (this Mac)", icon: "switch.2", items)
    }

    private func logItems() -> [NSMenuItem] {
        var logs: [(String, String)] = isSender
            ? [("VN11 bridge", "\(vn11Dir)/vn11_bridge.log")]
            : [("Remote receiver", "\(installDir)/receiver.log")]
        logs.append(("Mouse bridge", "\(installDir)/mouse.log"))
        return logs.map { title, path in ActionItem(title) { open(path: path) } }
    }

    // MARK: Actions

    private func serviceCommand(_ label: String, _ verb: String) -> String {
        let target = "\(launchDomain)/\(label)"
        let plist = quoted("\(launchAgentsDir)/\(label).plist")
        let load = "/bin/launchctl print \(target) >/dev/null 2>&1 || /bin/launchctl bootstrap \(launchDomain) \(plist)"
        switch verb {
        case "stop": return "/bin/launchctl bootout \(target)"
        case "start": return "\(load); /bin/launchctl kickstart \(target)"
        default: return "\(load); /bin/launchctl kickstart -k \(target)"
        }
    }

    private func remoteCommand(_ verb: String) -> String {
        guard isSender else { return serviceCommand(receiverLabel, verb) }
        let script = verb == "stop" ? "stop_vn11_bridge.sh" : verb == "start" ? "start_vn11_bridge.sh" : "reconnect_vn11.sh"
        return "cd \(quoted(vn11Dir)) && ./\(script)"
    }

    private func progress(_ verb: String, _ name: String) -> String {
        (verb == "stop" ? "Stopping" : verb == "start" ? "Starting" : "Restarting") + " \(name)"
    }

    private func service(_ label: String, _ verb: String, name: String) {
        run(progress(verb, name), serviceCommand(label, verb))
    }

    private func remote(_ verb: String) {
        run(progress(verb, isSender ? "VN11 bridge" : "remote receiver"), remoteCommand(verb))
    }

    private func restartAll() {
        var command = remoteCommand("restart")
        if status.local.mouseBridge != "none" { command += "; " + serviceCommand(mouseLabel, "restart") }
        run("Restarting everything", command)
    }
}

func open(url: String) {
    if let url = URL(string: url) { NSWorkspace.shared.open(url) }
}

func open(path: String, asText: Bool = false) {
    if asText {
        shell("/usr/bin/open -t \(quoted(path))")
    } else {
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
    }
}

// The board client only exchanges requests; it must not claim GUI focus.
if CommandLine.arguments.count == 6, CommandLine.arguments[1] == "--board-space" {
    peerChannel = 2
    let a = CommandLine.arguments
    let result = a[2] == "local" ? BoardSpaceInbox.request(a[3], a[4], a[5]) : switchFromBoard(a[2], a[3], a[4], a[5])
    FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject:result))
    exit(0)
}

let app = NSApplication.shared

// --snapshot <file.png>: draw the status panel once into a PNG and exit, to
// check the layout without opening the menu.
if let flag = CommandLine.arguments.firstIndex(of: "--snapshot"), CommandLine.arguments.count > flag + 1 {
    peerChannel = 2
    PeerPointer.shared.start()
    let panel = StatusPanel(frame: .zero)
    panel.appearance = NSAppearance(named: CommandLine.arguments.contains("--light") ? .aqua : .darkAqua)
    panel.update(gatherStatus(), busy: nil)
    let backdrop = NSBox(frame: panel.frame)
    backdrop.boxType = .custom
    backdrop.borderWidth = 0
    backdrop.fillColor = .windowBackgroundColor
    backdrop.appearance = panel.appearance
    backdrop.addSubview(panel)
    if let bitmap = backdrop.bitmapImageRepForCachingDisplay(in: backdrop.bounds) {
        backdrop.cacheDisplay(in: backdrop.bounds, to: bitmap)
        try? bitmap.representation(using: .png, properties: [:])?
            .write(to: URL(fileURLWithPath: CommandLine.arguments[flag + 1]))
    }
    // The menu-bar icon, enlarged, beside the panel image.
    if let icon = workstationIcon(pointSize: 64), let tiff = icon.tiffRepresentation,
       let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
        try? png.write(to: URL(fileURLWithPath: CommandLine.arguments[flag + 1] + ".icon.png"))
    }
    exit(0)
}


signal(SIGPIPE, SIG_IGN)
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
