import AppKit
import ApplicationServices

/// One element of an accessibility tree, captured at a point in time.
final class AXNode {
    let element: AXUIElement
    let pid: pid_t
    let role: String
    let subrole: String
    let title: String
    let label: String        // AXDescription
    let value: String
    let identifier: String
    let actions: [String]
    let enabled: Bool
    var children: [AXNode] = []

    init(element: AXUIElement, pid: pid_t) {
        self.element = element
        self.pid = pid
        role = AX.string(element, kAXRoleAttribute)
        subrole = AX.string(element, kAXSubroleAttribute)
        title = AX.string(element, kAXTitleAttribute)
        label = AX.string(element, kAXDescriptionAttribute)
        value = AX.string(element, kAXValueAttribute)
        identifier = AX.string(element, kAXIdentifierAttribute)
        var names: CFArray?
        AXUIElementCopyActionNames(element, &names)
        actions = names as? [String] ?? []
        enabled = (AX.attribute(element, kAXEnabledAttribute) as? Bool) ?? true
    }

    var isPressable: Bool { actions.contains(kAXPressAction as String) }
    var isTextInput: Bool { role == "AXTextField" || role == "AXSecureTextField" || subrole == "AXSecureTextField" }
    var isStaticText: Bool { role == "AXStaticText" }

    /// The element's own name, without looking at its children.
    var ownName: String {
        for candidate in [title, label, isStaticText ? value : ""] where !candidate.isEmpty { return candidate }
        return ""
    }

    /// Every piece of readable text at or below this element, in tree order.
    var texts: [String] {
        var result: [String] = []
        func visit(_ node: AXNode) {
            for candidate in [node.title, node.label, node.isStaticText ? node.value : ""] {
                let text = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty && !result.contains(text) { result.append(text) }
            }
            node.children.forEach(visit)
        }
        visit(self)
        return result
    }

    func walk(_ body: (AXNode) -> Void) {
        body(self)
        children.forEach { $0.walk(body) }
    }

    func dump(indent: Int = 0, into lines: inout [String]) {
        var line = String(repeating: "  ", count: indent) + role
        if !subrole.isEmpty { line += " (\(subrole))" }
        if !title.isEmpty { line += " title=\(title.debugDescription)" }
        if !label.isEmpty { line += " label=\(label.debugDescription)" }
        if !value.isEmpty { line += " value=\(String(value.prefix(80)).debugDescription)" }
        if !identifier.isEmpty { line += " id=\(identifier)" }
        if !actions.isEmpty { line += " actions=\(actions.joined(separator: ","))" }
        if !enabled { line += " disabled" }
        lines.append(line)
        children.forEach { $0.dump(indent: indent + 1, into: &lines) }
    }
}

enum AX {
    /// Accessibility calls go to other processes and can block, so they run here
    /// rather than on the main thread (which must stay free to service the panel).
    static let queue = DispatchQueue(label: "airdrop-mcp.accessibility")

    static var isTrusted: Bool { AXIsProcessTrusted() }

    /// Shows the system "grant Accessibility access" prompt if access is missing.
    @discardableResult
    static func requestTrust() -> Bool {
        AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    static func attribute(_ element: AXUIElement, _ name: String) -> AnyObject? {
        var value: AnyObject?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }

    static func string(_ element: AXUIElement, _ name: String) -> String {
        guard let value = attribute(element, name) else { return "" }
        if let text = value as? String { return text }
        if let number = value as? NSNumber { return number.stringValue }
        return ""
    }

    /// Captures the windows of a process as trees. Returns [] when the process
    /// exposes nothing (or Accessibility access is missing).
    static func windows(of pid: pid_t, maxDepth: Int = 25) -> [AXNode] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1.5)
        let windows = attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
        return windows.map { build($0, pid: pid, depth: 0, maxDepth: maxDepth) }
    }

    private static func build(_ element: AXUIElement, pid: pid_t, depth: Int, maxDepth: Int) -> AXNode {
        let node = AXNode(element: element, pid: pid)
        guard depth < maxDepth else { return node }
        let children = attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
        node.children = children.prefix(200).map { build($0, pid: pid, depth: depth + 1, maxDepth: maxDepth) }
        return node
    }

    @discardableResult
    static func press(_ node: AXNode) -> Bool {
        AXUIElementPerformAction(node.element, kAXPressAction as CFString) == .success
    }

    @discardableResult
    static func focus(_ node: AXNode) -> Bool {
        AXUIElementSetAttributeValue(node.element, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success
    }

    /// Sets a text field's value and reports whether the field now holds it.
    static func setValue(_ node: AXNode, _ text: String) -> Bool {
        guard AXUIElementSetAttributeValue(node.element, kAXValueAttribute as CFString, text as CFString) == .success
        else { return false }
        return string(node.element, kAXValueAttribute) == text
    }

    /// Types text as keyboard events delivered straight to one process.
    static func type(_ text: String, into pid: pid_t) {
        let source = CGEventSource(stateID: .combinedSessionState)
        for unit in text.utf16 {
            var character = unit
            for keyDown in [true, false] {
                guard let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: keyDown) else { continue }
                event.keyboardSetUnicodeString(stringLength: 1, unicodeString: &character)
                event.postToPid(pid)
            }
            usleep(40_000)
        }
    }

    static func pressReturn(in pid: pid_t) {
        let source = CGEventSource(stateID: .combinedSessionState)
        for keyDown in [true, false] {
            CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: keyDown)?.postToPid(pid)
        }
    }
}
