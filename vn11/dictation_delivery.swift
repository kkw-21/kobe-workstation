import AppKit
import ApplicationServices
import CryptoKit

// Text stays encrypted on the paired VN11 channel. Each operation has one
// UUID from focus capture to commit. A repeated commit cannot paste twice.
private func deliveryKey(_ config: PeerConfig) -> SymmetricKey {
    HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: Data(config.secret.utf8)),
        info: Data("workstation/vn11/dictation/v1".utf8), outputByteCount: 32)
}

struct DictationDelivery {
    let id = UUID().uuidString
    private let sender: PeerSender

    init?(host: String) {
        guard ["Starbase", "Marina"].contains(host) else { return nil }
        let file = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/kobe-workstation/accessory-peers/").appendingPathComponent(host + ".conf")
        var config = PeerConfig.load(path: file.path)
        guard config.role == "sender", !config.secret.isEmpty,
              [host.lowercased(), host.lowercased() + ".local"].contains(config.peerHost.lowercased()) else { return nil }
        config.accessoriesOnly = true
        config.timeoutMs = 900
        sender = PeerSender(config: config)
    }

    func begin() -> String? { sender.request(type: "dictation", body: "begin:" + id, attempts: 2) }

    func send(_ text: String) -> String {
        let data = Data(text.utf8)
        guard !data.isEmpty, data.count <= 1024 * 1024 else { return "size" }
        let key = deliveryKey(sender.config)
        var index = 0
        for start in stride(from: 0, to: data.count, by: 4096) {
            let chunk = data[start..<min(start + 4096, data.endIndex)]
            let header = "part:\(id):\(index)"
            guard let sealed = try? AES.GCM.seal(chunk, using: key, authenticating: Data(header.utf8)),
                  let blob = sealed.combined?.base64EncodedString(),
                  sender.request(type: "dictation", body: header + ":" + blob, attempts: 3) == "ok" else { return "transfer" }
            index += 1
        }
        return sender.request(type: "dictation", body: "paste:\(id):\(index)", attempts: 3) ?? "unconfirmed"
    }
}

private func axValue(_ target: AXUIElement, _ key: CFString) -> CFTypeRef? {
    var value: CFTypeRef?
    return AXUIElementCopyAttributeValue(target, key, &value) == .success ? value : nil
}

private struct PasteFocus {
    let field: AXUIElement
    let window: AXUIElement
    let pid: pid_t
    let bundle: String

    static func current() -> PasteFocus? {
        guard let app = NSWorkspace.shared.frontmostApplication, let id = app.bundleIdentifier,
              id != "com.apple.loginwindow" else { return nil }
        let pid = app.processIdentifier
        let owner = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(owner, 0.45)
        guard let raw = axValue(owner, kAXFocusedUIElementAttribute as CFString),
              CFGetTypeID(raw) == AXUIElementGetTypeID(),
              let w = axValue(owner, kAXFocusedWindowAttribute as CFString),
              CFGetTypeID(w) == AXUIElementGetTypeID() else { return nil }
        let field = raw as! AXUIElement
        guard axValue(field, kAXSubroleAttribute as CFString) as? String != "AXSecureTextField" else { return nil }
        return PasteFocus(field: field, window: w as! AXUIElement, pid: pid, bundle: id)
    }

    func matches(_ other: PasteFocus) -> Bool {
        pid == other.pid && CFEqual(window, other.window) && CFEqual(field, other.field)
    }
}

final class DictationReceiver {
    private var id: String?
    private var focus: PasteFocus?
    private var buffer = Data()
    private var nextPart = 0
    private var expiry = Date.distantPast
    private var receipt: String?

    func handle(_ body: String) -> String {
        let parts = body.split(separator: ":", maxSplits: 3).map(String.init)
        guard parts.count >= 2, UUID(uuidString: parts[1]) != nil else { return "invalid" }
        if parts[0] == "begin" {
            if id == parts[1], expiry > Date() { return receipt ?? ("ready:" + (focus?.bundle ?? "")) }
            guard AXIsProcessTrusted(), CGPreflightPostEventAccess() else { return "needs-accessibility" }
            guard let target = PasteFocus.current() else { return "no-field" }
            focus = target
            id = parts[1]
            buffer = Data()
            nextPart = 0
            receipt = nil
            expiry = Date().addingTimeInterval(1800)
            return "ready:" + target.bundle
        }
        guard expiry > Date(), id == parts[1] else { return "expired" }
        if let receipt { return receipt }
        if parts[0] == "part", parts.count == 4, let index = Int(parts[2]), index == nextPart,
           let data = Data(base64Encoded: parts[3]), data.count <= 4124,
           let box = try? AES.GCM.SealedBox(combined: data),
           let plain = try? AES.GCM.open(box, using: deliveryKey(peerConfig), authenticating: Data(parts.prefix(3).joined(separator: ":").utf8)),
           !plain.isEmpty, buffer.count + plain.count <= 1024 * 1024 {
            buffer.append(plain)
            nextPart += 1
            return "ok"
        }
        guard parts.count == 3, parts[0] == "paste", Int(parts[2]) == nextPart, nextPart > 0,
              let text = String(data: buffer, encoding: .utf8) else { return "invalid" }
        buffer = Data()
        let result = paste(text)
        receipt = result
        focus = nil
        peerLog("dictation receiver " + result)
        return result
    }

    private func paste(_ text: String) -> String {
        guard let focus, let current = PasteFocus.current(), focus.matches(current) else { return "focus-changed" }
        let board = NSPasteboard.general
        board.clearContents()
        guard board.setString(text, forType: .string) else { return "clipboard-error" }
        guard let stillFocused = PasteFocus.current(), focus.matches(stillFocused) else { return "clipboard-only" }
        // Use the same local Command-V chord as the confirmed mouse side-button
        // mapping. Rich editors receive a normal paste event and update their model.
        tapCombo(KeyCombo(keyCode: 9, flags: .maskCommand, osModifiers: ["command"]))
        return "paste-posted"
    }
}
