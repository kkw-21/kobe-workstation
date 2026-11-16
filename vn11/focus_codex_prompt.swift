import Cocoa
import ApplicationServices

let bundleIdentifier = "com.openai.codex"

func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else {
        return nil
    }
    return value
}

func string(_ element: AXUIElement, _ name: String) -> String {
    attribute(element, name) as? String ?? ""
}

func elements(_ element: AXUIElement, _ name: String) -> [AXUIElement] {
    attribute(element, name) as? [AXUIElement] ?? []
}

func element(_ root: AXUIElement, _ name: String) -> AXUIElement? {
    guard let value = attribute(root, name), CFGetTypeID(value) == AXUIElementGetTypeID() else {
        return nil
    }
    return unsafeBitCast(value, to: AXUIElement.self)
}

func promptScore(_ candidate: AXUIElement) -> Int {
    guard string(candidate, kAXRoleAttribute) == "AXTextArea" else { return 0 }
    if let enabled = attribute(candidate, kAXEnabledAttribute) as? Bool, !enabled { return 0 }
    let label = [kAXDescriptionAttribute, kAXTitleAttribute, kAXIdentifierAttribute,
                 "AXPlaceholderValue"].map { string(candidate, $0) }.joined(separator: " ").lowercased()
    if ["search", "terminal", "code editor"].contains(where: { label.contains($0) }) { return 0 }
    if ["prompt-textarea", "composer", "prompt-input"].contains(where: { label.contains($0) }) { return 100 }
    if ["ask codex", "ask anything", "message chatgpt", "send a message", "follow-up", "follow up",
        "type a message", "prompt", "message input"].contains(where: { label.contains($0) }) { return 80 }
    return 1
}

func findPrompt(_ window: AXUIElement) -> AXUIElement? {
    var queue: [AXUIElement] = [window]
    var index = 0
    var candidates: [(AXUIElement, Int)] = []
    let deadline = Date().addingTimeInterval(1.5)
    while index < queue.count && index < 1800 && Date() < deadline {
        let node = queue[index]
        index += 1
        let score = promptScore(node)
        if score > 0 { candidates.append((node, score)) }
        if score == 100 { return node }
        queue.append(contentsOf: elements(node, kAXChildrenAttribute))
    }
    // An unlabeled editor is safe only when it is the window's sole text area.
    let ranked = candidates.sorted { $0.1 > $1.1 }
    guard let best = ranked.first else { return nil }
    if best.1 > 1 {
        guard ranked.filter({ $0.1 == best.1 }).count == 1 else { return nil }
        return best.0
    }
    return candidates.count == 1 && index == queue.count ? best.0 : nil
}

for _ in 0..<4 {
    for running in NSWorkspace.shared.runningApplications where running.bundleIdentifier == bundleIdentifier {
        let app = AXUIElementCreateApplication(running.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.15)
        _ = AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        guard let window = element(app, kAXFocusedWindowAttribute)
                ?? element(app, kAXMainWindowAttribute)
                ?? elements(app, kAXWindowsAttribute).first else { continue }
        running.activate(options: [.activateAllWindows])
        _ = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        usleep(100_000)
        guard let prompt = findPrompt(window) else { continue }
        let result = AXUIElementSetAttributeValue(prompt, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        if result == .success, let focused = element(app, kAXFocusedUIElementAttribute),
           CFEqual(focused, prompt) {
            print("Codex/ChatGPT composer focused via AX (pid=\(running.processIdentifier))")
            exit(0)
        }
        fputs("Composer focus not confirmed (AX result=\(result.rawValue))\n", stderr)
    }
    usleep(150_000)
}

fputs("Codex/ChatGPT composer not found or focus not confirmed; open the intended chat and check Accessibility permission.\n", stderr)
exit(1)
