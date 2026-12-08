import AppKit
import ObjectiveC

/// Keeps the system AirDrop panel off screen.
///
/// The panel's windows belong to this process (its content is drawn into them
/// by a system helper), so they can be made fully transparent and
/// click-through. Accessibility still reads and operates them the same way;
/// the user just never sees them. Set `AIRDROP_MCP_SHOW_PANEL=1` to watch the
/// panel instead, which helps when debugging.
enum PanelHiding {
    static let enabled = ProcessInfo.processInfo.environment["AIRDROP_MCP_SHOW_PANEL"] == nil

    static func isPanel(_ window: NSWindow) -> Bool { window.className.hasPrefix("SHK") }

    static func install() {
        guard enabled else { return }
        hookOrdering()
        hookAlpha()
        // Covers any window that reaches the screen by a path the hooks miss.
        NotificationCenter.default.addObserver(
            forName: NSWindow.didUpdateNotification, object: nil, queue: .main
        ) { note in
            guard let window = note.object as? NSWindow, isPanel(window) else { return }
            if window.alphaValue != 0 { window.alphaValue = 0 }
            if !window.ignoresMouseEvents { window.ignoresMouseEvents = true }
        }
    }

    /// Makes a panel window transparent before it is put on screen, so it never flashes.
    private static func hookOrdering() {
        let selector = #selector(NSWindow.order(_:relativeTo:))
        guard let method = class_getInstanceMethod(NSWindow.self, selector) else { return }
        typealias Original = @convention(c) (NSWindow, Selector, NSWindow.OrderingMode, Int) -> Void
        let original = unsafeBitCast(method_getImplementation(method), to: Original.self)
        let replacement: @convention(block) (NSWindow, NSWindow.OrderingMode, Int) -> Void = { window, mode, other in
            if isPanel(window) {
                window.alphaValue = 0
                window.ignoresMouseEvents = true
            }
            original(window, selector, mode, other)
        }
        method_setImplementation(method, imp_implementationWithBlock(replacement))
    }

    /// The panel fades itself in; this pins its windows at zero instead.
    private static func hookAlpha() {
        let selector = #selector(setter: NSWindow.alphaValue)
        guard let method = class_getInstanceMethod(NSWindow.self, selector) else { return }
        typealias Original = @convention(c) (NSWindow, Selector, CGFloat) -> Void
        let original = unsafeBitCast(method_getImplementation(method), to: Original.self)
        let replacement: @convention(block) (NSWindow, CGFloat) -> Void = { window, alpha in
            original(window, selector, isPanel(window) ? 0 : alpha)
        }
        method_setImplementation(method, imp_implementationWithBlock(replacement))
    }
}
