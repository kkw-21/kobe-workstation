import Cocoa
import ApplicationServices

let bundleIdentifier = "com.anthropic.claudefordesktop"
let maxDepth = 48
let maxTabAttempts = 12

func attrString(_ element: AXUIElement, _ attribute: String) -> String {
    var value: CFTypeRef?
    let result = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
    guard result == .success, let value else { return "" }
    return String(describing: value)
}

func children(of element: AXUIElement) -> [AXUIElement] {
    var value: CFTypeRef?
    let result = AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value)
    guard result == .success, let children = value as? [AXUIElement] else { return [] }
    return children
}

func isClaudePrompt(_ element: AXUIElement) -> Bool {
    guard attrString(element, kAXRoleAttribute) == "AXTextArea" else { return false }
    let description = attrString(element, kAXDescriptionAttribute)
    let placeholder = attrString(element, "AXPlaceholderValue")
    let value = attrString(element, kAXValueAttribute)
    return description == "Prompt"
        || placeholder.hasPrefix("Type / for commands")
        || value.hasPrefix("Type / for commands")
}

func findPrompt(in element: AXUIElement, depth: Int = 0) -> AXUIElement? {
    guard depth <= maxDepth else { return nil }
    if isClaudePrompt(element) { return element }
    for child in children(of: element) {
        if let prompt = findPrompt(in: child, depth: depth + 1) {
            return prompt
        }
    }
    return nil
}

func focusedElement(in app: AXUIElement) -> AXUIElement? {
    var value: CFTypeRef?
    let result = AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &value)
    guard result == .success, let value else { return nil }
    return (value as! AXUIElement)
}

func pressTab() {
    let source = CGEventSource(stateID: .combinedSessionState)
    let down = CGEvent(keyboardEventSource: source, virtualKey: 48, keyDown: true)
    let up = CGEvent(keyboardEventSource: source, virtualKey: 48, keyDown: false)
    down?.post(tap: .cghidEventTap)
    up?.post(tap: .cghidEventTap)
    usleep(120_000)
}

guard let runningApp = NSWorkspace.shared.runningApplications.first(where: {
    $0.bundleIdentifier == bundleIdentifier
}) else {
    fputs("Claude process not found\n", stderr)
    exit(1)
}

runningApp.activate(options: [.activateAllWindows])
usleep(250_000)

let appElement = AXUIElementCreateApplication(runningApp.processIdentifier)

if let prompt = findPrompt(in: appElement) {
    let result = AXUIElementSetAttributeValue(prompt, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    print("Claude prompt focused via AX search: \(result.rawValue)")
    exit(result == .success ? 0 : 1)
}

for _ in 0..<maxTabAttempts {
    pressTab()
    if let focused = focusedElement(in: appElement), isClaudePrompt(focused) {
        let result = AXUIElementSetAttributeValue(focused, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        print("Claude prompt focused via AX tab traversal: \(result.rawValue)")
        exit(result == .success ? 0 : 1)
    }
}

fputs("Claude prompt text area not found\n", stderr)
exit(1)
