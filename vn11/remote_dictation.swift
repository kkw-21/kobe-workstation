import AppKit
import ApplicationServices
import CoreAudio

private func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
    var value: CFTypeRef?
    return AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success ? value : nil
}

private func element(_ parent: AXUIElement, _ key: String) -> AXUIElement? {
    guard let value = attribute(parent, key), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
    return (value as! AXUIElement)
}

private struct Viewer {
    let app: NSRunningApplication
    let window: AXUIElement
    let canvas: AXUIElement
    let name: String

    static func focused() -> Viewer? {
        guard let app = NSWorkspace.shared.frontmostApplication, app.bundleIdentifier == "com.apple.ScreenSharing" else { return nil }
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        guard let window = element(ax, "AXFocusedWindow"), let canvas = element(ax, "AXFocusedUIElement"),
              (attribute(canvas, "AXRole") as? String) == "AXSharedScreen",
              (attribute(canvas, "AXValue") as? NSNumber)?.boolValue == true,
              let owner = element(canvas, "AXWindow"), CFEqual(window, owner),
              let title = attribute(canvas, "AXTitle") as? String else { return nil }
        let host = title.lowercased()
        guard let name = ["Starbase", "Marina"].first(where: { host == $0.lowercased() || host == $0.lowercased() + ".local" }) else { return nil }
        return Viewer(app: app, window: window, canvas: canvas, name: name)
    }

    func matchesFocus() -> Bool {
        guard let current = Self.focused() else { return false }
        return current.name == name && CFEqual(window, current.window) && CFEqual(canvas, current.canvas)
    }
}

private enum DictationTarget {
    case sharedScreen(Viewer)
    case physicalStarbase

    var name: String {
        switch self {
        case let .sharedScreen(viewer): return viewer.name
        case .physicalStarbase: return "Starbase"
        }
    }

    var viewer: Viewer? {
        if case let .sharedScreen(viewer) = self { return viewer }
        return nil
    }
}

// Query Core Audio for capture by the local ChatGPT application or its audio
// helper. Merely posting a toggle does not tell us whether recording started.
enum ChatGPTMicrophone {
    static var active: Bool? {
        guard #available(macOS 14.2, *) else { return nil }
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = property(kAudioHardwarePropertyProcessObjectList)
        var bytes: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &bytes) == noErr, bytes > 0 else { return nil }
        var processes = [AudioObjectID](repeating: 0, count: Int(bytes) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &bytes, &processes) == noErr else { return nil }
        var foundIdle = false
        for process in processes {
            var bundle = property(kAudioProcessPropertyBundleID)
            var name: Unmanaged<CFString>?
            var length = UInt32(MemoryLayout.size(ofValue: name))
            guard AudioObjectGetPropertyData(process, &bundle, 0, nil, &length, &name) == noErr,
                  let id = name?.takeRetainedValue() as String?,
                  ["com.openai.codex", "com.openai.chat"].contains(where: { id == $0 || id.hasPrefix($0 + ".") }) else { continue }
            var input = property(kAudioProcessPropertyIsRunningInput)
            var running: UInt32 = 0
            length = UInt32(MemoryLayout.size(ofValue: running))
            guard AudioObjectGetPropertyData(process, &input, 0, nil, &length, &running) == noErr else { continue }
            if running != 0 { return true }
            foundIdle = true
        }
        return foundIdle ? false : nil
    }

    private static func property(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }
}

final class RemoteDictation: NSObject, NSWindowDelegate {
    static let shared = RemoteDictation()
    private var delivery: DictationDelivery?
    private var target: DictationTarget?
    private var starbaseSession: DictationDelivery?
    private var unsentText: String?
    private var postedStatus = ""
    private let statusQueue = DispatchQueue(label: "workstation.dictation.status")
    private func reportStage(_ stage: String) {
        guard let transaction = starbaseSession, postedStatus != stage else { return }
        postedStatus = stage
        statusQueue.async { _ = transaction.editorCommand(stage) }
    }

    private func watchEditor(_ transaction: DictationDelivery, session: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            guard self.generation == session, self.starbaseSession?.id == transaction.id else { return }
            self.statusQueue.async {
                let state = transaction.editorCommand("status")
                DispatchQueue.main.async {
                    guard self.generation == session, self.starbaseSession?.id == transaction.id else { return }
                    let expiredStart = state == "expired" && (self.phase == .preparing || self.phase == .startingMic)
                    if state == "cancelled" || state == "draft-on-starbase" || expiredStart {
                        self.cancelCapture(notifyReceiver: false)
                    } else { self.watchEditor(transaction, session: session) }
                }
            }
        }
    }

    private func stopFailedCapture(_ message: String) {
        guard starbaseSession != nil else { hint.stringValue = message; return }
        peerLog("Starbase capture ended: " + message)
        phase = .cancelling
        generation += 1
        reportStage("abandon")
        finishCancellation()
    }
    private var window: NSPanel?
    private var editor = NSTextView()
    private let hint = NSTextField(labelWithString: "")
    private let copyButton = NSButton()
    private let pasteButton = NSButton()
    private let cancelButton = NSButton()
    private enum DraftRecovery { case refocus, copyOnly }
    private var recovery: DraftRecovery?
    private var originalApplication: String?
    private enum CapturePhase { case idle, preparing, startingMic, recording, transcribing, delivering, cancelling }
    private var phase: CapturePhase = .idle
    private var recordingSince: TimeInterval?
    private var shortEmptyDeadline: TimeInterval?
    private var nextAfterCancel: DictationTarget?
    private var finishing: Bool { phase == .transcribing || phase == .delivering || phase == .cancelling }
    private var uptime: TimeInterval { ProcessInfo.processInfo.systemUptime }
    private var generation = 0
    private var finishOnFocus = false
    private var stopWhenReady = false
    private var discardResult = false

    // ChatGPT can insert its transcript using Cmd-V. A bare AppKit agent
    // needs a real Edit menu for standard text-view keyboard equivalents.
    private func installEditMenu() {
        let menu = NSApp.mainMenu ?? NSMenu()
        if menu.items.contains(where: { $0.submenu?.items.contains(where: { $0.action == #selector(NSText.paste(_:)) }) == true }) { return }
        let edit = NSMenu(title: "Edit")
        for (title, action, key) in [("Cut", #selector(NSText.cut(_:)), "x"),
                                     ("Copy", #selector(NSText.copy(_:)), "c"),
                                     ("Paste", #selector(NSText.paste(_:)), "v"),
                                     ("Select All", #selector(NSText.selectAll(_:)), "a")] {
            edit.addItem(withTitle: title, action: action, keyEquivalent: key)
        }
        if menu.items.isEmpty { menu.addItem(withTitle: "VN11", action: nil, keyEquivalent: "").submenu = NSMenu() }
        menu.addItem(withTitle: "Edit", action: nil, keyEquivalent: "").submenu = edit
        NSApp.mainMenu = menu
    }

    private func userPressedOK() {
        if phase == .cancelling { nextAfterCancel = target; return }
        if starbaseSession != nil {
            switch phase {
            case .preparing, .startingMic, .transcribing:
                cancelCapture(notifyReceiver: true)
                return
            default: break
            }
        }
        finish()
    }

    private func cancelCapture(notifyReceiver: Bool) {
        guard target != nil, phase != .cancelling else { return }
        if notifyReceiver { reportStage("cancel") }
        let previous = phase
        phase = .cancelling
        generation += 1  // invalidate polls, transcript settling and delivery callbacks
        let session = generation
        peerLog("dictation cancelled during " + String(describing: previous))
        if previous == .startingMic || previous == .recording {
            // The start toggle may have been posted before Core Audio reports
            // capture. Stop only our confirmed active microphone, exactly once.
            stopCancelledMic(session, deadline: uptime + (previous == .startingMic ? 10 : 0))
        } else if previous == .transcribing {
            drainCancelledTranscript(session)
        } else { finishCancellation() }
    }

    private func drainCancelledTranscript(_ session: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now()+2) {
            if self.generation == session { self.finishCancellation() }
        }
    }

    private func stopCancelledMic(_ session: Int, deadline: TimeInterval) {
        guard generation == session, phase == .cancelling else { return }
        if ChatGPTMicrophone.active == true {
            tapRightControl()
            // Keep the private view briefly to absorb a final transcript.
            drainCancelledTranscript(session)
        } else if uptime < deadline {
            DispatchQueue.main.asyncAfter(deadline: .now()+0.12) { self.stopCancelledMic(session, deadline: deadline) }
        } else { finishCancellation() }
    }

    private func finishCancellation() {
        // Send cancellation before starting a queued session on the same peer.
        let session = generation
        statusQueue.async {
            DispatchQueue.main.async {
                guard self.generation == session, self.phase == .cancelling else { return }
                let next = self.nextAfterCancel
                self.window?.close()
                if let next { self.begin(next) }
            }
        }
    }

    // A second OK completes the transaction pinned by the first OK.
    func handleOK() -> Bool {
        // A draft on another display must never capture an OK intended for a local app.
        if let target {
            if NSApp.isActive, window?.isKeyWindow == true {
                userPressedOK()
                return true
            }
            if target.name == "Starbase", Viewer.focused()?.name == target.name {
                return handlePhysicalOK(host: target.name)
            }
            return false
        }
        guard let viewer = Viewer.focused() else { return false }
        begin(.sharedScreen(viewer))
        return true
    }

    func handlePhysicalOK(host: String) -> Bool {
        guard ["starbase", "starbase.local"].contains(host.lowercased()) else { return false }
        if target != nil {
            // The second physical OK may arrive after Universal Control
            // took key focus. Finish the same transaction once the editor is key.
            guard target?.name == "Starbase" else { return false }
            if phase == .cancelling || phase == .transcribing || phase == .startingMic || phase == .preparing {
                userPressedOK()
                return true
            }
            finishOnFocus = true
            NSApp.activate(ignoringOtherApps: true)
            window?.makeKeyAndOrderFront(nil)
            if finishOnFocus, window?.isKeyWindow == true {
                finishOnFocus = false
                userPressedOK()
            }
            return true
        }
        begin(.physicalStarbase)
        return true
    }

    private func begin(_ destination: DictationTarget) {
        if ChatGPTMicrophone.active == true {
            // This tap belongs to the already-running local dictation.
            tapRightControl()
            return
        }
        let transaction = DictationDelivery(host: destination.name)
        let onStarbase = destination.name == "Starbase"
        let readiness = onStarbase ? transaction?.beginEditor() : transaction?.begin()
        if readiness == "handled" || readiness == "busy" { return }
        guard let transaction, readiness?.hasPrefix("ready:") == true else {
            let message: String
            switch readiness {
            case nil: message = destination.name + " 未响应，请稍后再按 OK。"
            case "needs-accessibility": message = "请在目标 Mac 授予 VN11 辅助功能权限。"
            default: message = "请在 " + destination.name + " 点进输入框，再按 OK。"
            }
            let notice = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 360, height: 54),
                                 styleMask: [.nonactivatingPanel, .titled], backing: .buffered, defer: false)
            notice.title = "听写未开始"
            notice.isReleasedWhenClosed = false
            notice.hidesOnDeactivate = false
            notice.ignoresMouseEvents = true
            let label = NSTextField(labelWithString: message)
            label.frame = NSRect(x: 14, y: 16, width: 335, height: 22)
            notice.contentView?.addSubview(label)
            notice.center()
            notice.orderFrontRegardless()
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { notice.close() }
            peerLog("dictation receiver unavailable: " + (readiness ?? "offline"))
            return
        }
        originalApplication = readiness.map { String($0.dropFirst("ready:".count)) }
        delivery = transaction
        if onStarbase { starbaseSession = transaction }
        present(destination)
        if onStarbase { watchEditor(transaction, session: generation) }
    }

    private func present(_ destination: DictationTarget) {
        installEditMenu()
        target = destination
        editor = NSTextView()
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 465, height: 190),
                            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window = panel
        // ChatGPT delivers the transcript to a key NSTextView on the Mac
        // with the microphone. The visible editor lives on the paired Mac.
        if starbaseSession != nil {
            panel.alphaValue = 0
            panel.sharingType = .none
            panel.isExcludedFromWindowsMenu = true
        }
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.delegate = self
        panel.title = "ChatGPT 听写 → " + destination.name
        let scroll = NSScrollView(frame: NSRect(x: 16, y: 50, width: 433, height: 96))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        editor.frame = scroll.contentView.bounds
        editor.isRichText = false
        editor.isVerticallyResizable = true
        editor.autoresizingMask = [.width]
        editor.font = .systemFont(ofSize: 17)
        editor.string = ""
        scroll.documentView = editor
        hint.frame = NSRect(x: 16, y: 153, width: 433, height: 26)
        hint.stringValue = "正在准备 M3 上的 ChatGPT 听写…"
        let paste = pasteButton
        paste.title = "粘贴到 " + destination.name
        paste.target = self
        paste.action = #selector(finish)
        paste.isHidden = false
        paste.sizeToFit()
        paste.setFrameOrigin(NSPoint(x: 449 - paste.frame.width, y: 10))
        let cancel = cancelButton
        cancel.title = "取消"
        cancel.target = self
        cancel.action = #selector(closePanel)
        cancel.isHidden = false
        cancel.frame = NSRect(x: 14, y: 10, width: 70, height: 30)
        copyButton.title = "复制文字"
        copyButton.target = self
        copyButton.action = #selector(copyDraft)
        copyButton.frame = NSRect(x: 88, y: 10, width: 90, height: 30)
        copyButton.isHidden = true
        for view in [scroll, hint, paste, cancel, copyButton] { panel.contentView?.addSubview(view) }
        // Keep the local editor near the remote window on multi-display desks.
        panel.center()
        var topLeft = CGPoint.zero, size = CGSize.zero
        if let viewer = destination.viewer, let pos = attribute(viewer.window, "AXPosition"), let dimensions = attribute(viewer.window, "AXSize"),
           CFGetTypeID(pos) == AXValueGetTypeID(), CFGetTypeID(dimensions) == AXValueGetTypeID(),
           AXValueGetValue(pos as! AXValue, .cgPoint, &topLeft), AXValueGetValue(dimensions as! AXValue, .cgSize, &size),
           let primary = NSScreen.screens.first {
            let center = NSPoint(x: topLeft.x + size.width / 2, y: primary.frame.maxY - topLeft.y - size.height / 2)
            if NSScreen.screens.contains(where: { $0.frame.contains(center) }) {
                panel.setFrameOrigin(NSPoint(x:center.x - panel.frame.width / 2, y:center.y - panel.frame.height / 2))
            }
        }
        // On the physical display the two OK presses are the controls. Keep
        // a real first responder for ChatGPT without showing the draft form.
        if case .physicalStarbase = destination {
            panel.setContentSize(NSSize(width: 435, height: 38))
            scroll.frame = NSRect(x: 0, y: 0, width: 1, height: 1)
            scroll.alphaValue = 0
            paste.isHidden = true
            cancel.isHidden = true
            hint.frame = NSRect(x: 12, y: 7, width: 410, height: 23)
            if let screen = NSScreen.main {
                panel.setFrameTopLeftPoint(NSPoint(x: screen.visibleFrame.minX + 16,
                                                   y: screen.visibleFrame.maxY - 12))
            }
        }
        phase = .preparing
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(editor)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        if finishOnFocus {
            finishOnFocus = false
            userPressedOK()
        }
        guard phase == .preparing, let panel = window else { return }
        let session = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            guard session == self.generation, panel.isKeyWindow, self.phase == .preparing else { return }
            guard !NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.codex").isEmpty ||
                  !NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.chat").isEmpty else {
                self.stopFailedCapture("请在 MacBook 打开 ChatGPT，再重新开始。")
                return
            }
            panel.makeFirstResponder(self.editor)
            guard ChatGPTMicrophone.active == false else {
                self.stopFailedCapture("无法确认 ChatGPT 麦克风空闲，请取消后重试。")
                return
            }
            self.phase = .startingMic
            self.hint.stringValue = "正在等 ChatGPT 打开麦克风…"
            tapRightControl()
            peerLog("ChatGPT start requested for " + (self.target?.name ?? "viewer"))
            self.observeMicrophone(session, deadline: .now() + 10)
        }
    }

    private func observeMicrophone(_ session: Int, deadline: DispatchTime) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            guard self.generation == session, let destination = self.target, !self.finishing else { return }
            let active = ChatGPTMicrophone.active
            if self.phase == .startingMic {
                if active == true {
                    self.phase = .recording
                    self.recordingSince = self.uptime
                    self.reportStage("recording")
                    peerLog("ChatGPT microphone active for " + destination.name)
                    self.hint.stringValue = "麦克风已打开。请说话，再按 OK 粘贴。"
                    if self.stopWhenReady { self.finish(); return }
                } else if DispatchTime.now() >= deadline {
                    self.phase = .idle
                    self.stopFailedCapture("未检测到 ChatGPT 开始录音，请取消后重试。")
                    if self.discardResult { self.window?.close() }
                    return
                }
            } else if self.phase == .recording, active == false {
                // A physical Control tap or ChatGPT itself may have stopped it.
                self.finish()
                return
            }
            self.observeMicrophone(session, deadline: deadline)
        }
    }

    @objc private func copyDraft() {
        if WorkstationClipboard.write(editor.string, for: .userCopy) { closePanel() }
    }

    @objc private func closePanel() {
        if starbaseSession != nil { cancelCapture(notifyReceiver: true); return }
        if phase == .recording || phase == .startingMic || finishing {
            discardResult = true
            if phase == .recording || phase == .startingMic { finish() }
            hint.stringValue = "已取消，等待 ChatGPT 结束本次听写。"
        } else { window?.close() }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard phase != .recording && phase != .startingMic && !finishing else { closePanel(); return false }
        return true
    }

    func windowWillClose(_ notification: Notification) {
        phase = .idle
        recordingSince = nil
        shortEmptyDeadline = nil
        nextAfterCancel = nil
        stopWhenReady = false
        finishOnFocus = false
        discardResult = false
        generation += 1
        target = nil
        delivery = nil
        starbaseSession = nil
        postedStatus = ""
        unsentText = nil
        window = nil
        editor.string = ""
        recovery = nil
        originalApplication = nil
    }

    @objc private func finish() {
        guard !finishing, let destination = target else { return }
        if let unsentText, let transaction = starbaseSession {
            delivery = transaction
            phase = .delivering
            deliver(unsentText, to: destination.name, session: generation)
            return
        }
        if let recovery {
            guard recovery == .refocus else { return }
            // Only a user action can bind a rejected draft to a newly selected field.
            // Do not use a new transaction after an unconfirmed final commit.
            let text = editor.string
            guard !text.isEmpty else { return }
            if let viewer = destination.viewer { viewer.app.activate(options: []) }
            let transaction = DictationDelivery(host: destination.name)
            let readiness = transaction?.begin()
            guard let transaction, let originalApplication, readiness == "ready:" + originalApplication else {
                fallback(.refocus, message: readiness == nil ? "目标 Mac 未响应。可再按 OK 重试。" : "请点回原应用的输入框，再按 OK。")
                return
            }
            self.recovery = nil
            delivery = transaction
            phase = .delivering
            restore(destination, text, generation)
            return
        }
        if phase == .preparing || phase == .startingMic { stopWhenReady = true; return }
        let wasRecording = phase == .recording
        phase = .transcribing
        let session = generation
        if starbaseSession != nil, let start = recordingSince, uptime - start < 1.2 {
            shortEmptyDeadline = uptime + 4
        }
        if wasRecording {
            if ChatGPTMicrophone.active == true {
                tapRightControl()
                peerLog("ChatGPT finish requested for " + destination.name)
            }
        }
        reportStage("transcribing")
        hint.stringValue = "正在等 ChatGPT 把转写文字填进本地输入框…"
        // ChatGPT can return the final transcript asynchronously after the
        // second tap. Only accept text delivered into this session's own editor.
        settle(destination, session, previous: editor.string, stable: 0, attempts: 0)
    }

    private func settle(_ destination: DictationTarget, _ session: Int, previous: String, stable: Int, attempts: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            guard self.generation == session else { return }
            let text = self.editor.string
            let quiet = !self.editor.hasMarkedText() && previous == text ? stable + 1 : 0
            if quiet >= 3 && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if self.discardResult { self.window?.close(); return }
                guard self.starbaseSession != nil || self.window?.isKeyWindow == true else {
                    self.phase = .idle
                    self.hint.stringValue = "转写已就绪，按 OK 粘贴。"
                    return
                }
                peerLog("ChatGPT transcript received for " + destination.name)
                self.restore(destination, text, session)
            } else if let deadline = self.shortEmptyDeadline, self.uptime >= deadline,
                      text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !self.editor.hasMarkedText() {
                self.stopFailedCapture("短录音没有返回文字，已收起。")
            } else if attempts < 400 {
                self.settle(destination, session, previous: text, stable: quiet, attempts: attempts + 1)
            } else {
                if self.discardResult { self.window?.close(); return }
                peerLog("ChatGPT returned no text to the local editor before timeout")
                self.phase = .idle
                self.stopFailedCapture("未收到转写。请确认 ChatGPT 的单击键是右 Control。")
            }
        }
    }

    private func restore(_ destination: DictationTarget, _ text: String, _ session: Int) {
        // An inactive Screen Sharing process can have no AXFocusedWindow.
        // Reactivate it, then require the original window AND canvas before paste.
        phase = .delivering
        window?.orderOut(nil)
        if starbaseSession != nil {
            deliver(text, to: destination.name, session: session)
        } else if let viewer = destination.viewer {
            viewer.app.activate(options: [])
            checkFocus(viewer, text, session, attempts: 10)
        } else {
            // The receiver validates the original field again at paste time.
            deliver(text, to: destination.name, session: session)
        }
    }

    private func checkFocus(_ viewer: Viewer, _ text: String, _ session: Int, attempts: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            guard self.generation == session else { return }
            if self.discardResult { self.window?.close(); return }
            if !viewer.matchesFocus() {
                if attempts > 0 { self.checkFocus(viewer, text, session, attempts: attempts - 1) }
                else { self.fallback(.refocus, message: "请在原共享窗口选择输入框，再按 OK。") }
                return
            }
            self.deliver(text, to: viewer.name, session: session)
        }
    }

    private func deliver(_ text: String, to name: String, session: Int) {
        guard let delivery = self.delivery else { return }
        // Never re-send an unconfirmed commit from the UI. Its first copy
        // may already have inserted the text even when the reply was lost.
        self.delivery = nil
        let remoteEditor = starbaseSession != nil
        DispatchQueue.global(qos: .userInitiated).async {
            var result = delivery.send(text, resumeEditor: remoteEditor)
            var replacement: DictationDelivery?
            // If the receiver restarted, the old commit may have succeeded.
            // Recover the transcript into a review-only editor, never auto-paste it.
            if remoteEditor, result == "expired", let fresh = DictationDelivery(host: name),
               fresh.beginEditor(reviewOnly: true)?.hasPrefix("ready:") == true {
                replacement = fresh
                result = fresh.send(text, resumeEditor: true)
            }
            let finalResult = result
            let recoveredSession = replacement
            DispatchQueue.main.async {
                guard self.generation == session else { return }
                let result = finalResult
                if let recoveredSession {
                    self.starbaseSession = recoveredSession
                    self.watchEditor(recoveredSession, session: session)
                }
                peerLog("dictation " + name + " receipt: " + result)
                if ["inserted", "paste-posted", "draft-on-starbase", "cancelled"].contains(result) {
                    self.window?.close()
                } else if remoteEditor {
                    // Keep the exact text and operation ID when a reply is lost.
                    // A later OK queries the receiver before sending more data.
                    self.unsentText = text
                    self.phase = .idle
                    peerLog("Starbase transcript retained for delivery: " + result)
                } else {
                    if ["focus-changed", "clipboard-only", "transfer", "expired", "clipboard-error"].contains(result) {
                        self.fallback(.refocus, message: "文字已保留。在 " + name + " 点回原应用的输入框，再按 OK。")
                    } else {
                        self.fallback(.copyOnly, message: "未确认插入（" + result + "）。请先查看目标，再决定是否复制。")
                    }
                }
            }
        }
    }

    private func fallback(_ state: DraftRecovery, message: String) {
        recovery = state
        // Keep the draft if the original session disconnected or lost control.
        if let panel = window, let scroll = editor.enclosingScrollView, scroll.alphaValue == 0 {
            panel.setContentSize(NSSize(width: 465, height: 190))
            scroll.frame = NSRect(x: 16, y: 50, width: 433, height: 96)
            scroll.alphaValue = 1
            hint.frame = NSRect(x: 16, y: 153, width: 433, height: 26)
        }
        copyButton.isHidden = false
        pasteButton.isHidden = state == .copyOnly
        cancelButton.isHidden = false
        hint.stringValue = message
        phase = .idle
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(editor)
        editor.selectAll(nil)
        peerLog("dictation retained locally; viewer or clipboard unavailable")
    }
}
