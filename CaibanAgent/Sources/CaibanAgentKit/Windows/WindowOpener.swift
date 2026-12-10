// Window opening: a Codex window, or a Claude Code tab, on a chosen desktop.
// Moved from menu/space_control.swift (the merged dev-branch version).
import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CaibanObjC

// New standalone chat is the Codex-specific command in the unified app.
func startCodexSession(_ window: AXUIElement, _ app: AXUIElement, _ running: NSRunningApplication) -> Bool {
    func focused() -> Bool {
        guard running.isActive, let focused = attribute(app,"AXFocusedWindow") else { return false }
        return CFEqual(focused,window)
    }
    AXUIElementSetAttributeValue(window,kAXMainAttribute as CFString,kCFBooleanTrue)
    AXUIElementSetAttributeValue(app,kAXFocusedWindowAttribute as CFString,window)
    for _ in 0..<12 where !focused() { actionPause(0.05) }
    // Text Input Sources asserts the main thread.
    guard focused(), let code = onMain({ standaloneChatKey() }), let down = CGEvent(keyboardEventSource:nil,virtualKey:code,keyDown:true),
          let up = CGEvent(keyboardEventSource:nil,virtualKey:code,keyDown:false) else { return false }
    down.flags = [.maskCommand,.maskAlternate]
    up.flags = down.flags
    guard focused() else { return false }
    down.postToPid(running.processIdentifier)
    up.postToPid(running.processIdentifier)
    return true
}

func standaloneChatKey() -> CGKeyCode? {
    let sources = [TISCopyCurrentKeyboardLayoutInputSource(), TISCopyCurrentASCIICapableKeyboardLayoutInputSource()]
    for source in sources.compactMap({ $0?.takeRetainedValue() }) {
        guard let raw = TISGetInputSourceProperty(source,kTISPropertyUnicodeKeyLayoutData) else { continue }
        let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue()
        guard let bytes = CFDataGetBytePtr(data) else { continue }
        let layout = UnsafeRawPointer(bytes).assumingMemoryBound(to:UCKeyboardLayout.self)
        for code in UInt16(0)..<128 {
            var dead:UInt32 = 0, count = 0, character:UniChar = 0
            if UCKeyTranslate(layout,code,UInt16(kUCKeyActionDisplay),0,UInt32(LMGetKbdType()),OptionBits(kUCKeyTranslateNoDeadKeysMask),&dead,1,&count,&character) == noErr,
               count == 1, character == 111 || character == 79 { return code }
        }
    }
    return nil
}


func openClaudeDraft(_ pid:pid_t, _ space:UInt64, _ display:CGDirectDisplayID,
                     _ item:AXUIElement, _ accessibleWindows:CFArray, _ draftTitles:CFArray) -> Int64 {
    boardOpenClaudeDraft(pid,space,display,item,accessibleWindows,draftTitles)
}

func openClaudeCode(_ display:String, _ screen:CGDirectDisplayID, _ space:String) -> String {
    let bundle = "com.anthropic.claudefordesktop"
    guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier:bundle) else { return "not-installed" }
    guard let target = liveSpaces(display).first(where:{ $0["uuid"] as? String == space }),
          let managed = target["managedID"] as? NSNumber, managed.uint64Value > 0 else { return "missing" }
    guard target["fullscreen"] as? Bool == false else { return "fullscreen" }
    func current() -> Bool { liveSpaces(display).contains { $0["current"] as? Bool == true && $0["uuid"] as? String == space } }
    func wait(_ seconds:TimeInterval, _ check:() -> Bool) -> Bool {
        let end = ProcessInfo.processInfo.systemUptime + seconds
        while !check() {
            if ProcessInfo.processInfo.systemUptime >= end { return false }
            actionPause(0.04)
        }
        return true
    }
    let selected = selectDesktop(display,space)
    guard ["ok","requested"].contains(selected) else { return selected }
    guard wait(2,current) else { return "unconfirmed" }

    let bounds = CGDisplayBounds(screen)
    func belongs(_ id:CGWindowID) -> Bool {
        (windowSpaces(boardConnection(),7,[NSNumber(value:id)] as CFArray) as? [NSNumber]) == [managed]
    }
    func running() -> NSRunningApplication? { NSRunningApplication.runningApplications(withBundleIdentifier:bundle).first }
    if running() == nil {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        NSWorkspace.shared.openApplication(at:url,configuration:config)
    }
    guard wait(5,{ running()?.isFinishedLaunching == true }), let proc = running() else { return "app-command" }
    let app = AXUIElementCreateApplication(proc.processIdentifier)
    AXUIElementSetMessagingTimeout(app,1)
    func menu(_ titles:[String]) -> AXUIElement? {
        guard let bar = attribute(app,"AXMenuBar") else { return nil }
        return children(unsafeDowncast(bar,to:AXUIElement.self)).flatMap(children).flatMap(children).first {
            titles.contains(attribute($0,"AXTitle") as? String ?? "") && attribute($0,"AXEnabled") as? Bool == true
        }
    }
    let newWindow = ["New Session in New Window","在新窗口中新建会话","在新窗口中创建新会话","在新視窗中新增工作階段"]
    let newTab = ["New Session","新建会话","新会话","新增工作階段"]
    let code = ["Code","代码","程式碼"]
    func windows() -> [AXUIElement] {
        (attribute(app,"AXWindows") as? [AXUIElement] ?? []).filter { attribute($0,"AXSubrole") as? String == "AXStandardWindow" }
    }
    func onTarget(_ window:AXUIElement) -> Bool {
        // Electron's cached AXPosition can still describe the old monitor.
        // The compositor owns both the actual displayed frame and Space membership.
        guard let id = windowID(window), belongs(id),
              let info = (CGWindowListCopyWindowInfo(.optionIncludingWindow,id) as? [[String:Any]])?.first,
              info[kCGWindowIsOnscreen as String] as? Bool == true,
              let raw = info[kCGWindowBounds as String] as? NSDictionary,
              let frame = CGRect(dictionaryRepresentation:raw) else { return false }
        return bounds.contains(CGPoint(x:frame.midX,y:frame.midY))
    }
    func focused(_ id:CGWindowID) -> Bool {
        guard let win = attribute(app,"AXFocusedWindow") else { return false }
        return windowID(unsafeDowncast(win,to:AXUIElement.self)) == id
    }
    // A popped-out session cannot host tabs. Claude's File > New Session
    // always targets the main workspace, which has the Chat/Code mode picker.
    func isWorkspace(_ window:AXUIElement) -> Bool {
        var queue = [window], index = 0
        while index < queue.count && index < 400 {
            let element = queue[index]
            index += 1
            if attribute(element,"AXRole") as? String == "AXRadioButton",
               code.contains(attribute(element,"AXTitle") as? String ?? "") { return true }
            queue.append(contentsOf:children(element))
        }
        return false
    }
    guard wait(5,{ menu(newWindow) != nil || menu(code) != nil }) else { return "claude-code-command" }
    if menu(newWindow) == nil {
        guard let item = menu(code), AXUIElementPerformAction(item,kAXPressAction as CFString) == .success,
              wait(3,{ menu(newWindow) != nil }) else { return "claude-code-command" }
    }
    if !current() {
        let status = selectDesktop(display,space)
        guard ["ok","requested"].contains(status), wait(2,current) else { return "unconfirmed" }
    }
    if let window = windows().first(where:{ onTarget($0) && isWorkspace($0) }), let id = windowID(window) {
        proc.activate(options:[])
        AXUIElementPerformAction(window,kAXRaiseAction as CFString)
        AXUIElementSetAttributeValue(window,kAXMainAttribute as CFString,kCFBooleanTrue)
        AXUIElementSetAttributeValue(app,kAXFocusedWindowAttribute as CFString,window)
        guard wait(1,{ current() && focused(id) && onTarget(window) }),
              let item = menu(newTab), AXUIElementPerformAction(item,kAXPressAction as CFString) == .success else { return "claude-code-command" }
        return current() && focused(id) ? "ok" : "placement"
    }
    guard let item = menu(newWindow), current() else { return "claude-code-command" }
    let existing = (attribute(app,"AXWindows") as? [AXUIElement] ?? []).compactMap(windowID)
    let result = openClaudeDraft(proc.processIdentifier,managed.uint64Value,screen,item,existing as CFArray,
                                newTab.map { $0.lowercased() } as CFArray)
    if result == -1 { return "unsupported" }
    if result == -2 { return "claude-code-command" }
    if result == -3 { return "recording" }
    guard result > 0, let id = CGWindowID(exactly:result), current(),
          wait(1,{ windows().contains { windowID($0) == id && onTarget($0) } }),
          let window = windows().first(where:{ windowID($0) == id }) else { return "placement" }
    proc.activate(options:[])
    AXUIElementPerformAction(window,kAXRaiseAction as CFString)
    return wait(0.7,{ focused(id) && current() && onTarget(window) }) ? "ok" : "placement"
}


func boardMoveCodexWindow(_ window:UInt32,_ space:UInt64) { PrivateAPI.moveWindow(window,toSpace:space) }
func openDesktopApp(_ kind:String,_ display:String,_ screen:CGDirectDisplayID,_ space:String) -> String {
    guard let target = liveSpaces(display).first(where: { $0["uuid"] as? String == space }) else { return "missing" }
    guard target["fullscreen"] as? Bool != true else { return "fullscreen" }
    let bundles = ["codex":"com.openai.codex","youtube":"com.google.Chrome"]
    guard let bundle = bundles[kind] else { return "invalid" }
    guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier:bundle) else { return "not-installed" }
    func current() -> Bool { liveSpaces(display).contains { $0["current"] as? Bool == true && $0["uuid"] as? String == space } }
    if NSRunningApplication.runningApplications(withBundleIdentifier:bundle).isEmpty {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        NSWorkspace.shared.openApplication(at:url,configuration:config)
    }
    for _ in 0..<60 {
        actionPause(0.1)
        guard let pid = NSRunningApplication.runningApplications(withBundleIdentifier:bundle).first?.processIdentifier else { continue }
        let app = AXUIElementCreateApplication(pid)
        guard let menuBar = attribute(app,"AXMenuBar") else { continue }
        let menus = children(unsafeDowncast(menuBar,to:AXUIElement.self))
        func menuItem(_ titles:[String]) -> AXUIElement? {
            menus.flatMap({ children($0) }).flatMap({ children($0) }).first { titles.contains(attribute($0,"AXTitle") as? String ?? "") }
        }
        let item = menuItem(["New Window","新建窗口","新窗口"])
        if kind != "youtube" && item == nil { continue }
        func windows() -> [AXUIElement] { attribute(app,"AXWindows") as? [AXUIElement] ?? [] }
        // Include off-Space windows even if AX does not currently enumerate them.
        let existing = (CGWindowListCopyWindowInfo(.optionAll,kCGNullWindowID) as? [[String:Any]] ?? []).filter { ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid }
        let before = Set(existing.compactMap { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value })
        let existingAX = Set(windows().compactMap(windowID))
        if kind == "youtube" {
            guard let executable = Bundle(url:url)?.executableURL else { return "not-installed" }
            let launcher = Process()
            launcher.executableURL = executable
            launcher.arguments = ["--new-window","https://www.youtube.com/"]
            launcher.standardOutput = FileHandle.nullDevice
            launcher.standardError = FileHandle.nullDevice
            do { try launcher.run() } catch { return "app-command" }
        } else if let item, AXUIElementPerformAction(item,kAXPressAction as CFString) != .success { return "app-command" }
        for _ in 0..<60 {
            actionPause(0.08)
            let candidate = windows().first(where:{ attribute($0,"AXSubrole") as? String == "AXStandardWindow" && windowID($0).map { !before.contains($0) && !existingAX.contains($0) } == true })
            guard let window = candidate, let id = windowID(window) else { continue }
            let bounds = CGDisplayBounds(screen)
            var pos = CGPoint(x:bounds.minX+28,y:bounds.minY+48)
            if let value = AXValueCreate(.cgPoint,&pos) { AXUIElementSetAttributeValue(window,kAXPositionAttribute as CFString,value) }
            actionPause(0.15)
            guard let managed = target["managedID"] as? NSNumber, managed.uint64Value > 0 else { return "missing" }
            func placed() -> Bool {
                (windowSpaces(boardConnection(),7,[NSNumber(value:id)] as CFArray) as? [NSNumber] ?? []).contains(managed)
            }
            if kind == "codex", !placed() { boardMoveCodexWindow(id,managed.uint64Value) }
            for _ in 0..<16 where !placed() { actionPause(0.05) }
            guard placed() else { return "placement" }
            if !current() { _ = selectDesktop(display,space) }
            for _ in 0..<20 where !current() { actionPause(0.05) }
            func visibleOnScreen() -> Bool {
                guard let info = (CGWindowListCopyWindowInfo([.optionOnScreenOnly,.excludeDesktopElements],0) as? [[String:Any]])?.first(where:{ ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == id }),
                      let rect = info[kCGWindowBounds as String] as? NSDictionary, let frame = CGRect(dictionaryRepresentation:rect) else { return false }
                return bounds.contains(CGPoint(x:frame.minX+20,y:frame.minY+20))
            }
            for _ in 0..<16 where !visibleOnScreen() { actionPause(0.05) }
            guard current(), visibleOnScreen() else { return "placement" }
            NSRunningApplication(processIdentifier:pid)?.activate(options:[])
            AXUIElementPerformAction(window,kAXRaiseAction as CFString)
            if kind == "codex" {
                guard let running = NSRunningApplication(processIdentifier:pid),
                      startCodexSession(window,app,running) else { return "app-command" }
                // App commands are asynchronous. Confirm focus and placement
                // after the new editor has had a chance to take focus.
                actionPause(0.20)
                guard let focus = attribute(app,"AXFocusedWindow"),
                      windowID(unsafeDowncast(focus,to:AXUIElement.self)) == id,
                      placed(), current(), visibleOnScreen() else { return "placement" }
            }
            return "ok"
        }
        return "app-window"
    }
    return "app-command"
}

