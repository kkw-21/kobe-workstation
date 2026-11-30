import AppKit
import ApplicationServices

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

    // Resolve the menu labels in the viewer's own localization, including
    // installations with a per-app language different from the system language.
    func shareClipboard() -> Bool {
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        guard let bar = element(ax, "AXMenuBar"), let menus = attribute(bar, "AXChildren") as? [AXUIElement] else { return false }
        var edit = Set(["Edit"])
        var shared = Set(["Use Shared Clipboard"])
        var send = Set(["Send Clipboard"])
        if let url = app.bundleURL?.appendingPathComponent("Contents/Resources/MainMenu.loctable"),
           let data = try? Data(contentsOf: url),
           let table = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String:Any] {
            for case let language as [String:String] in table.values {
                if let value = language["163.title"] { edit.insert(value) }
                if let value = language["100521.title"] { shared.insert(value) }
                if let value = language["281.title"] { send.insert(value) }
            }
        }
        for menu in menus where edit.contains(attribute(menu, "AXTitle") as? String ?? "") {
            guard let submenu = (attribute(menu, "AXChildren") as? [AXUIElement])?.first,
                  let items = attribute(submenu, "AXChildren") as? [AXUIElement] else { continue }
            func item(_ names: Set<String>) -> AXUIElement? {
                items.first { names.contains(attribute($0, "AXTitle") as? String ?? "") }
            }
            guard let toggle = item(shared) else { continue }
            if let mark = attribute(toggle, "AXMenuItemMarkChar") as? String, !mark.isEmpty { return true }
            guard let manual = item(send), (attribute(manual, "AXEnabled") as? NSNumber)?.boolValue == true else { return false }
            return AXUIElementPerformAction(manual, kAXPressAction as CFString) == .success
        }
        return false
    }
}

final class RemoteDictation: NSObject, NSWindowDelegate {
    static let shared = RemoteDictation()
    private var target: Viewer?
    private var window: NSPanel?
    private let editor = NSTextView()
    private let hint = NSTextField(labelWithString: "")
    private let copyButton = NSButton()
    private var finishing = false
    private var generation = 0
    private var needsDictationStart = false

    // Called on the HID run loop. Pin the viewer at the first physical OK.
    func handleOK() -> Bool {
        if target != nil {
            if window?.isKeyWindow == true { finish() }
            else if !finishing {
                NSApp.activate(ignoringOtherApps: true)
                window?.makeKeyAndOrderFront(nil)
            }
            return true
        }
        guard let viewer = Viewer.focused() else { return false }
        present(viewer)
        return true
    }

    private func present(_ viewer: Viewer) {
        target = viewer
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 465, height: 190),
                            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window = panel
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.delegate = self
        panel.title = "MacBook 听写 → " + viewer.name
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
        hint.stringValue = "对着 MacBook 说话，再按一次 VN11 OK 即可粘贴。"
        let paste = NSButton(title: "粘贴到 " + viewer.name, target: self, action: #selector(finish))
        paste.sizeToFit()
        paste.setFrameOrigin(NSPoint(x: 449 - paste.frame.width, y: 10))
        let cancel = NSButton(title: "取消", target: self, action: #selector(closePanel))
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
        if let pos = attribute(viewer.window, "AXPosition"), let dimensions = attribute(viewer.window, "AXSize"),
           CFGetTypeID(pos) == AXValueGetTypeID(), CFGetTypeID(dimensions) == AXValueGetTypeID(),
           AXValueGetValue(pos as! AXValue, .cgPoint, &topLeft), AXValueGetValue(dimensions as! AXValue, .cgSize, &size),
           let primary = NSScreen.screens.first {
            let center = NSPoint(x: topLeft.x + size.width / 2, y: primary.frame.maxY - topLeft.y - size.height / 2)
            if NSScreen.screens.contains(where: { $0.frame.contains(center) }) {
                panel.setFrameOrigin(NSPoint(x:center.x - panel.frame.width / 2, y:center.y - panel.frame.height / 2))
            }
        }
        needsDictationStart = true
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(editor)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        guard needsDictationStart, let panel = window else { return }
        let session = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            guard session == self.generation, panel.isKeyWindow, self.needsDictationStart, !self.finishing else { return }
            self.needsDictationStart = false
            if !NSApp.sendAction(NSSelectorFromString("startDictation:"), to: NSApp, from: self.editor) {
                self.hint.stringValue = "请用 Mac 听写快捷键开始，或在下方输入文字。"
            }
        }
    }

    @objc private func copyDraft() {
        let board = NSPasteboard.general
        board.clearContents()
        if board.setString(editor.string, forType: .string) { closePanel() }
    }

    @objc private func closePanel() { window?.close() }

    func windowWillClose(_ notification: Notification) {
        _ = NSApp.sendAction(NSSelectorFromString("stopDictation:"), to: NSApp, from: editor)
        generation += 1
        target = nil
        window = nil
        finishing = false
        editor.string = ""
    }

    @objc private func finish() {
        guard !finishing, let viewer = target else { return }
        finishing = true
        let session = generation
        _ = NSApp.sendAction(NSSelectorFromString("stopDictation:"), to: NSApp, from: editor)
        // Let the input method commit its final marked text before copying.
        settle(viewer, session, previous: editor.string, stable: 0, attempts: 0)
    }

    private func settle(_ viewer: Viewer, _ session: Int, previous: String, stable: Int, attempts: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            guard self.generation == session else { return }
            let text = self.editor.string
            let quiet = !self.editor.hasMarkedText() && previous == text ? stable + 1 : 0
            if quiet >= 3 && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                guard self.window?.isKeyWindow == true else { self.finishing = false; return }
                self.restore(viewer, text, session)
            } else if attempts < 18 {
                self.settle(viewer, session, previous: text, stable: quiet, attempts: attempts + 1)
            } else {
                self.hint.stringValue = "请确认听写文字后再按 OK，或点取消。"
                self.finishing = false
            }
        }
    }

    private func restore(_ viewer: Viewer, _ text: String, _ session: Int) {
        // An inactive Screen Sharing process can have no AXFocusedWindow.
        // Reactivate it, then require the original window AND canvas before paste.
        window?.orderOut(nil)
        viewer.app.activate(options: [])
        checkFocus(viewer, text, session, attempts: 10)
    }

    private func checkFocus(_ viewer: Viewer, _ text: String, _ session: Int, attempts: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            guard self.generation == session else { return }
            if !viewer.matchesFocus() {
                if attempts > 0 { self.checkFocus(viewer, text, session, attempts: attempts - 1) }
                else { self.fallback() }
                return
            }
            let board = NSPasteboard.general
            board.clearContents()
            guard board.setString(text, forType: .string), viewer.shareClipboard() else { self.fallback(); return }
            let change = board.changeCount
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) {
                guard self.generation == session else { return }
                guard viewer.matchesFocus(), board.changeCount == change,
                      CGPreflightPostEventAccess(),
                      let commandDown = CGEvent(keyboardEventSource: nil, virtualKey: 55, keyDown: true),
                      let commandUp = CGEvent(keyboardEventSource: nil, virtualKey: 55, keyDown: false),
                      let down = CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: true),
                      let up = CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: false) else { self.fallback(); return }
                commandDown.flags = .maskCommand
                commandUp.flags = []
                down.flags = .maskCommand
                up.flags = .maskCommand
                commandDown.post(tap: .cghidEventTap)
                usleep(25000)
                down.post(tap: .cghidEventTap)
                usleep(25000)
                up.post(tap: .cghidEventTap)
                commandUp.post(tap: .cghidEventTap)
                peerLog("dictation paste requested for " + viewer.name)
                self.closePanel()
            }
        }
    }

    private func fallback() {
        // Keep the draft if the original session disconnected or lost control.
        copyButton.isHidden = false
        hint.stringValue = "请重新选中原共享输入框，或从这里复制文字。"
        finishing = false
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(editor)
        editor.selectAll(nil)
        peerLog("dictation retained locally; viewer or clipboard unavailable")
    }
}
