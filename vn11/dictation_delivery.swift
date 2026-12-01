import AppKit
import ApplicationServices
import CryptoKit
import Carbon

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

    func begin() -> String? { sender.request(type: "dictation", body: "begin:" + id, attempts: 3) }

    func beginEditor(reviewOnly: Bool = false) -> String? {
        sender.request(type: "dictation", body: (reviewOnly ? "recover:" : "editor:") + id, attempts: 3)
    }
    func editorCommand(_ command: String) -> String? {
        sender.request(type: "dictation", body: command + ":" + id, attempts: 2)
    }

    func send(_ text: String, resumeEditor: Bool = false) -> String {
        let data = Data(text.utf8)
        guard !data.isEmpty, data.count <= 1024 * 1024 else { return "size" }
        let key = deliveryKey(sender.config)
        var first = 0
        if resumeEditor {
            guard let state = editorCommand("status") else { return "offline" }
            guard state.hasPrefix("part:") else { return state }
            guard let index = Int(state.dropFirst(5)), index >= 0, index <= (data.count + 4095) / 4096 else { return "invalid" }
            first = index
        }
        var index = first
        for start in stride(from: first * 4096, to: data.count, by: 4096) {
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
    enum Anchor {
        case field(AXUIElement)
        case chatWindow([UInt32])

        // Record counts only. A click or keystroke can change the DOM caret
        // inside the same Electron window even when AX exposes no element.
        static func inputCounts() -> [UInt32] {
            [CGEventType.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown].map {
                CGEventSource.counterForEventType(.combinedSessionState, eventType: $0)
            }
        }
    }
    let anchor: Anchor
    let window: AXUIElement
    let pid: pid_t
    let bundle: String

    // Universal Control can own the frontmost process while the receiving
    // app still owns the menu bar and the focused document on this Mac.
    static func current(prepare: Bool = false) -> PasteFocus? {
        let workspace = NSWorkspace.shared
        guard let front = workspace.frontmostApplication else {
            if prepare { peerLog("dictation receiver: no frontmost application") }
            return nil
        }
        let underUniversalControl = front.bundleIdentifier == "com.apple.universalcontrol"
        guard let app = underUniversalControl ? workspace.menuBarOwningApplication : front,
              let id = app.bundleIdentifier,
              id != "com.apple.loginwindow" else {
            if prepare { peerLog("dictation receiver: no active document owner") }
            return nil
        }
        let owner = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(owner, 0.25)
        func element(_ object: AXUIElement, _ key: String) -> AXUIElement? {
            guard let value = axValue(object, key as CFString),
                  CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
            return (value as! AXUIElement)
        }
        func snapshot() -> PasteFocus? {
            guard !IsSecureEventInputEnabled() else { return nil }
            var raw: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(owner, kAXFocusedUIElementAttribute as CFString, &raw)
            if status == .success, let raw, CFGetTypeID(raw) == AXUIElementGetTypeID() {
                let field = raw as! AXUIElement
                guard axValue(field, kAXSubroleAttribute as CFString) as? String != "AXSecureTextField",
                      let window = element(field, kAXWindowAttribute) ?? element(owner, kAXFocusedWindowAttribute)
                else { return nil }
                return PasteFocus(anchor: .field(field), window: window, pid: app.processIdentifier, bundle: id)
            }
            // ChatGPT Work can return kAXErrorNoValue for its focused web
            // editor while the window continues to accept ordinary Cmd-V.
            guard id == "com.openai.codex", status == .noValue,
                  let window = element(owner, kAXFocusedWindowAttribute) else { return nil }
            return PasteFocus(anchor: .chatWindow(Anchor.inputCounts()), window: window,
                              pid: app.processIdentifier, bundle: id)
        }
        if underUniversalControl && prepare {
            guard workspace.menuBarOwningApplication?.processIdentifier == app.processIdentifier else { return nil }
            let raised = AXUIElementSetAttributeValue(owner, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
            if raised != .success { _ = app.activate(options: []) }
            for _ in 0..<8 {
                if workspace.frontmostApplication?.processIdentifier == app.processIdentifier { break }
                RunLoop.current.run(until: Date().addingTimeInterval(0.025))
            }
            guard workspace.frontmostApplication?.processIdentifier == app.processIdentifier else {
                peerLog("dictation receiver could not activate the menu bar owner")
                return nil
            }
        }
        if let focus = snapshot() { return focus }
        guard prepare else { return nil }
        _ = AXUIElementSetAttributeValue(owner, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        for _ in 0..<4 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.035))
            if let focus = current() { return focus.pid == app.processIdentifier ? focus : nil }
        }
        var raw: CFTypeRef?
        let fieldStatus = AXUIElementCopyAttributeValue(owner, kAXFocusedUIElementAttribute as CFString, &raw)
        let role = element(owner, kAXFocusedUIElementAttribute).flatMap { axValue($0, kAXRoleAttribute as CFString) as? String }
        let windowStatus = AXUIElementCopyAttributeValue(owner, kAXFocusedWindowAttribute as CFString, &raw)
        peerLog("dictation focus unavailable for " + id + " field=" + String(fieldStatus.rawValue)
                + " role=" + (role ?? "-") + " window=" + String(windowStatus.rawValue))
        return nil
    }

    func matches(_ other: PasteFocus) -> Bool {
        guard pid == other.pid, CFEqual(window, other.window) else { return false }
        switch (anchor, other.anchor) {
        case let (.field(first), .field(second)): return CFEqual(first, second)
        case let (.chatWindow(first), .chatWindow(second)): return first == second
        default: return false
        }
    }
}

// The receiver owns the visible editor. Showing it does not activate the
// bridge or take focus from the document that will receive the transcript.
private final class StarbaseDraftPanel: NSObject, NSWindowDelegate {
    let window: NSPanel
    let editor = NSTextView()
    let hint = NSTextField(labelWithString: "正在准备听写…")
    let pasteButton = NSButton()
    var retry: (() -> Void)?
    var dismiss: (() -> Void)?

    override init() {
        window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 450, height: 165),
                         styleMask: [.titled, .closable, .nonactivatingPanel], backing: .buffered, defer: false)
        super.init()
        window.title = "Starbase 听写"
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.becomesKeyOnlyIfNeeded = true
        window.level = .floating
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        window.delegate = self
        hint.frame = NSRect(x: 14, y: 128, width: 426, height: 24)
        let scroll = NSScrollView(frame: NSRect(x: 14, y: 49, width: 422, height: 74))
        scroll.borderType = .bezelBorder
        scroll.hasVerticalScroller = true
        editor.frame = scroll.contentView.bounds
        editor.autoresizingMask = .width
        editor.isRichText = false
        editor.isEditable = true
        editor.font = .systemFont(ofSize: 16)
        scroll.documentView = editor
        pasteButton.title = "粘贴"
        pasteButton.target = self
        pasteButton.action = #selector(attempt)
        pasteButton.frame = NSRect(x: 354, y: 10, width: 84, height: 30)
        pasteButton.isHidden = true
        let cancel = NSButton(title: "取消", target: self, action: #selector(cancelDraft))
        cancel.frame = NSRect(x: 12, y: 10, width: 82, height: 30)
        cancel.keyEquivalent = "\u{1b}"
        for view in [hint, scroll, pasteButton, cancel] { window.contentView?.addSubview(view) }
        window.center()
    }

    func review(_ text: String, hint message: String) {
        editor.string = text
        editor.isEditable = true
        pasteButton.isHidden = false
        hint.stringValue = message
        window.orderFrontRegardless()
    }

    @objc private func cancelDraft() { window.close() }
    @objc private func attempt() { retry?() }
    func windowWillClose(_ notification: Notification) { dismiss?() }
}

final class DictationReceiver {
    private var panel: StarbaseDraftPanel?
    private var originalBundle: String?
    private var pendingReview = false
    private var reviewOnly = false
    private var editorDeadline = Date.distantPast
    private var lastContact = Date.distantPast
    private var endedSessions: [(id: String, result: String)] = []

    private func endSession(_ result: String) {
        if let id {
            endedSessions.append((id, result))
            if endedSessions.count > 64 { endedSessions.removeFirst() }
        }
        focus = nil
        buffer.removeAll()
        receipt = result
    }

    private func abandonEmptySession(expired: Bool = false) {
        // A failed microphone must not erase text the user typed on Starbase.
        if let panel, !panel.editor.string.isEmpty {
            pendingReview = true
            receipt = "draft-on-starbase"
            buffer.removeAll()
            panel.review(panel.editor.string, hint: "听写已结束。可以编辑或粘贴这份草稿。")
        } else {
            endSession(expired ? "expired" : "cancelled")
            closeEditor()
        }
    }

    private func checkEditorLifetime(_ session: String) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.id == session, self.panel != nil, !self.pendingReview else { return }
            if Date() >= self.editorDeadline || Date().timeIntervalSince(self.lastContact) >= 15 {
                self.abandonEmptySession(expired: true)
            } else { self.checkEditorLifetime(session) }
        }
    }

    private func closeEditor() {
        panel?.window.delegate = nil
        panel?.window.close()
        panel = nil
        pendingReview = false
    }

    private func retryEditor() {
        guard pendingReview, let panel else { return }
        let text = panel.editor.string
        guard !text.isEmpty else { return }
        panel.window.orderOut(nil)
        guard let target = PasteFocus.current(prepare: true), originalBundle == nil || target.bundle == originalBundle else {
            panel.review(text, hint: "请点回目标应用的输入框，再按 OK。")
            return
        }
        focus = target
        let result = paste(text)
        focus = nil
        if result == "paste-posted" {
            receipt = result
            closeEditor()
        } else {
            panel.review(text, hint: "文字已保留。请点回目标输入框，再按 OK。")
        }
        peerLog("Starbase draft retry " + result)
    }

    private var id: String?
    private var focus: PasteFocus?
    private var buffer = Data()
    private var nextPart = 0
    private var expiry = Date.distantPast
    private var receipt: String?

    func handle(_ body: String) -> String {
        let parts = body.split(separator: ":", maxSplits: 3).map(String.init)
        guard parts.count >= 2, UUID(uuidString: parts[1]) != nil else { return "invalid" }
        if let ended = endedSessions.last(where: { $0.id == parts[1] }) { return ended.result }
        let wantsEditor = parts[0] == "editor" || parts[0] == "recover"
        if wantsEditor || parts[0] == "begin" {
            if id != parts[1], let panel {
                if pendingReview {
                    if parts[0] == "editor" { retryEditor(); return "handled" }
                    return "busy"
                }
                if expiry > Date() { panel.window.orderFrontRegardless(); return "busy" }
                closeEditor()
            }
            if id == parts[1], expiry > Date() { return receipt ?? ("ready:" + (focus?.bundle ?? "")) }
            guard AXIsProcessTrusted(), CGPreflightPostEventAccess() else { return "needs-accessibility" }
            let target = PasteFocus.current(prepare: true)
            guard wantsEditor || target != nil else { return "no-field" }
            reviewOnly = parts[0] == "recover"
            originalBundle = target?.bundle
            focus = target
            id = parts[1]
            buffer = Data()
            nextPart = 0
            receipt = nil
            expiry = Date().addingTimeInterval(1800)
            if wantsEditor {
                let draft = StarbaseDraftPanel()
                draft.retry = { [weak self] in self?.retryEditor() }
                draft.dismiss = { [weak self] in
                    self?.endSession("cancelled")
                    self?.panel = nil
                    self?.pendingReview = false
                }
                panel = draft
                draft.window.orderFrontRegardless()
                lastContact = Date()
                editorDeadline = Date().addingTimeInterval(15)
                checkEditorLifetime(parts[1])
            }
            return "ready:" + (target?.bundle ?? "")
        }
        guard expiry > Date(), id == parts[1] else { return "expired" }
        if let receipt { return receipt }
        lastContact = Date()
        if parts[0] == "abandon" { abandonEmptySession(); return receipt ?? "cancelled" }
        if parts[0] == "status" { return "part:" + String(nextPart) }
        if parts[0] == "cancel" {
            endSession("cancelled"); closeEditor(); return "cancelled"
        }
        if parts[0] == "recording" || parts[0] == "transcribing" {
            editorDeadline = parts[0] == "recording" ? expiry : Date().addingTimeInterval(75)
            panel?.hint.stringValue = parts[0] == "recording" ? "正在听写。再按一次 OK 结束。" : "正在转写…"
            return "ok"
        }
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
        let typed = panel?.editor.string ?? ""
        let draft = typed.isEmpty ? text : typed + "\n" + text
        panel?.editor.string = draft
        var result = typed.isEmpty && !reviewOnly ? paste(text) : "review"
        if let panel {
            if result == "paste-posted" { closeEditor() }
            else {
                pendingReview = true
                panel.review(draft, hint: "文字已保留。请点回目标输入框，再按 OK。")
                result = "draft-on-starbase"
            }
        }
        receipt = result
        focus = nil
        peerLog("dictation receiver " + result)
        return result
    }

    private func paste(_ text: String) -> String {
        guard let focus else { return "focus-changed" }
        let workspace = NSWorkspace.shared
        let front = workspace.frontmostApplication
        if front?.bundleIdentifier == "com.apple.universalcontrol" {
            guard workspace.menuBarOwningApplication?.processIdentifier == focus.pid else { return "focus-changed" }
        } else if front?.processIdentifier != focus.pid { return "focus-changed" }
        guard let current = PasteFocus.current(prepare: true), focus.matches(current),
              workspace.frontmostApplication?.processIdentifier == focus.pid else { return "focus-changed" }
        guard WorkstationClipboard.write(text, for: .localInsertion) else { return "clipboard-error" }
        guard let stillFocused = PasteFocus.current(), focus.matches(stillFocused) else { return "clipboard-only" }
        // Use the same local Command-V chord as the confirmed mouse side-button
        // mapping. Rich editors receive a normal paste event and update their model.
        guard workspace.frontmostApplication?.processIdentifier == focus.pid else { return "clipboard-only" }
        tapCombo(KeyCombo(keyCode: 9, flags: .maskCommand, osModifiers: ["command"]))
        return "paste-posted"
    }
}
