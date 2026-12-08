import AppKit

/// A recipient shown in the AirDrop panel.
struct Device {
    let name: String
    let detail: String
    let node: AXNode

    var json: [String: Any] {
        detail.isEmpty ? ["name": name] : ["name": name, "detail": detail]
    }
}

/// What the AirDrop panel (and any related system prompt) shows right now.
struct PanelSnapshot {
    var windows: [AXNode] = []
    var devices: [Device] = []
    var codeFields: [AXNode] = []
    var buttons: [AXNode] = []
    var texts: [String] = []

    private static let recipientIdentifier = "dd.nodeBody"
    private static let chromeSubroles: Set<String> = [
        "AXCloseButton", "AXMinimizeButton", "AXZoomButton", "AXFullScreenButton", "AXToolbarButton",
    ]
    /// Buttons that belong to the panel itself, not to a recipient.
    private static let controlNames: Set<String> = [
        "cancel", "done", "close", "ok", "send", "back", "stop", "try again", "show more", "show less", "options",
    ]
    private static let nonDeviceRoles: Set<String> = [
        "AXWindow", "AXTextField", "AXSecureTextField", "AXMenuButton", "AXPopUpButton", "AXCheckBox", "AXLink",
    ]

    static func capture(pids: [pid_t]) -> PanelSnapshot {
        var snapshot = PanelSnapshot()
        snapshot.windows = pids.flatMap { AX.windows(of: $0) }
        for window in snapshot.windows {
            for text in window.texts where !snapshot.texts.contains(text) { snapshot.texts.append(text) }
            window.walk { node in
                if node.isTextInput && node.enabled { snapshot.codeFields.append(node) }
                if node.role == "AXButton" && !chromeSubroles.contains(node.subrole) && !node.texts.isEmpty {
                    snapshot.buttons.append(node)
                }
            }
        }
        // Recipients carry a stable identifier in the system panel. The looser
        // structural search is a fallback for releases where that changes.
        for window in snapshot.windows {
            window.walk { node in
                guard node.identifier == recipientIdentifier, node.isPressable, let name = node.texts.first,
                      !snapshot.devices.contains(where: { $0.name == name }) else { return }
                snapshot.devices.append(
                    Device(name: name, detail: node.texts.dropFirst().joined(separator: " · "), node: node))
            }
        }
        if snapshot.devices.isEmpty {
            snapshot.windows.forEach { collectDevices(in: $0, into: &snapshot.devices) }
        }
        return snapshot
    }

    /// A recipient is the outermost pressable element that carries a name and is
    /// not one of the panel's own controls.
    private static func collectDevices(in node: AXNode, into devices: inout [Device]) {
        let texts = node.texts
        if node.isPressable, node.enabled,
           !nonDeviceRoles.contains(node.role), !chromeSubroles.contains(node.subrole),
           let name = texts.first, !controlNames.contains(name.lowercased()) {
            if !devices.contains(where: { $0.name == name }) {
                devices.append(Device(name: name, detail: texts.dropFirst().joined(separator: " · "), node: node))
            }
            return
        }
        node.children.forEach { collectDevices(in: $0, into: &devices) }
    }

    func button(named names: Set<String>) -> AXNode? {
        buttons.first { button in button.texts.contains { names.contains($0.lowercased()) } }
    }
}

enum Phase: String {
    case idle
    case panelOpen = "panel_open"
    case sending
    case codeRequired = "code_required"
    case completed
    case failed
    case cancelled

    var isActive: Bool { self == .panelOpen || self == .sending || self == .codeRequired }
}

/// Drives the system AirDrop panel: opens it through the public
/// `NSSharingService` API, then reads and operates it through Accessibility.
@MainActor
final class AirDropController: NSObject, NSSharingServiceDelegate {
    private static let serviceBundleID = "com.apple.share.AirDrop.send"

    private var service: NSSharingService?
    private var phase: Phase = .idle
    private var items: [String] = []
    private var target: String?
    private var failure: String?
    private var panelText: [String] = []
    private var codeAttempts = 0
    /// The progress text the panel shows next to the chosen recipient.
    private var recipientStatus: String?
    private var preexistingServicePIDs: Set<pid_t> = []
    /// Bumped whenever a panel is opened or closed, so a monitor loop from an
    /// earlier operation can tell that it has been superseded.
    private var generation = 0
    private var operationInFlight = false

    // MARK: - Public operations

    func status() -> [String: Any] {
        var result: [String: Any] = [
            "accessibility_granted": AX.isTrusted,
            "airdrop_available": NSSharingService(named: .sendViaAirDrop) != nil,
            "macos_version": ProcessInfo.processInfo.operatingSystemVersionString,
            "transfer": transferJSON(),
        ]
        if !AX.isTrusted {
            AX.requestTrust()
            result["action_needed"] = Self.accessibilityHelp
        }
        return result
    }

    func listDevices(waitSeconds: Double) async throws -> [String: Any] {
        try requireAccessibility()
        guard phase != .sending && phase != .codeRequired else {
            throw ToolError("A transfer is in progress. Wait for it to finish or call airdrop_cancel first.")
        }
        try beginOperation()
        defer { operationInFlight = false }

        try openPanel(with: [try Self.discoveryPlaceholder()], descriptions: [])
        var devices: [Device] = []
        let deadline = Date().addingTimeInterval(waitSeconds)
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: 600_000_000)
            for device in await snapshot().devices where !devices.contains(where: { $0.name == device.name }) {
                devices.append(device)
            }
        }
        closePanel()
        phase = .idle

        var result: [String: Any] = ["devices": devices.map(\.json), "count": devices.count]
        if devices.isEmpty {
            result["hint"] = "No devices found. The receiving device must be unlocked, nearby, with Wi-Fi and "
                + "Bluetooth on, and set to receive from Contacts Only (if you are in their contacts) or Everyone. "
                + "Devices can take a few seconds to appear; try again with a larger wait_seconds."
        }
        return result
    }

    func send(paths: [String], device query: String,
              deviceWait: Double, timeout: Double) async throws -> [String: Any] {
        try requireAccessibility()
        guard phase != .sending && phase != .codeRequired else {
            throw ToolError("Another transfer is in progress. Wait for it to finish or call airdrop_cancel first.")
        }
        let (shareItems, descriptions) = try Self.resolveItems(paths: paths)
        try beginOperation()
        defer { operationInFlight = false }

        try openPanel(with: shareItems, descriptions: descriptions)
        target = query
        let myGeneration = generation

        var seen: [String] = []
        var chosen: Device?
        let deadline = Date().addingTimeInterval(deviceWait)
        search: while Date() < deadline {
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard myGeneration == generation, phase == .panelOpen else {
                throw ToolError("The AirDrop panel was closed before a device was chosen.")
            }
            let devices = await snapshot().devices
            for name in devices.map(\.name) where !seen.contains(name) { seen.append(name) }
            switch Self.match(query, in: devices) {
            case .one(let device):
                chosen = device
                break search
            case .ambiguous(let names):
                closePanel()
                phase = .failed
                failure = "ambiguous device name"
                throw ToolError("\"\(query)\" matches more than one device: \(names.joined(separator: ", ")). "
                    + "Call airdrop_send again with the exact name.")
            case .none:
                continue
            }
        }
        guard let chosen else {
            closePanel()
            phase = .failed
            failure = "device not found"
            let visible = seen.isEmpty ? "No devices were visible." : "Visible devices: \(seen.joined(separator: ", "))."
            throw ToolError("Device \"\(query)\" did not appear within \(Int(deviceWait))s. \(visible) "
                + "Make sure it is unlocked, nearby and can receive AirDrop from this Mac.")
        }

        target = chosen.name
        let pressed = await onAXQueue { AX.press(chosen.node) }
        guard pressed else {
            closePanel()
            phase = .failed
            failure = "could not select device"
            throw ToolError("Found \"\(chosen.name)\" but could not select it in the AirDrop panel.")
        }
        phase = .sending
        await monitor(timeout: timeout)
        return transferJSON()
    }

    func submitCode(_ code: String, timeout: Double) async throws -> [String: Any] {
        try requireAccessibility()
        guard phase == .sending || phase == .codeRequired else {
            throw ToolError("There is no transfer waiting for a code. Current state: \(phase.rawValue).")
        }
        try beginOperation()
        defer { operationInFlight = false }

        let fields = await snapshot().codeFields
        guard !fields.isEmpty else {
            throw ToolError("No code field is visible. Text currently on screen: \(panelText.joined(separator: " | "))")
        }
        await onAXQueue { Self.enter(code, into: fields) }
        try? await Task.sleep(nanoseconds: 800_000_000)

        // Some prompts submit themselves once the last digit is in. Confirm only
        // if the field is still there.
        let after = await snapshot()
        if !after.codeFields.isEmpty {
            let pid = fields[0].pid
            await onAXQueue {
                if let confirm = Self.defaultButton(in: after)
                    ?? after.button(named: ["continue", "ok", "send", "connect", "next", "submit", "allow", "done"]) {
                    AX.press(confirm)
                } else {
                    AX.pressReturn(in: pid)
                }
            }
        }
        codeAttempts += 1
        phase = .sending
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        await monitor(timeout: timeout)
        return transferJSON()
    }

    func waitForTransfer(waitSeconds: Double) async -> [String: Any] {
        if phase == .sending && waitSeconds > 0 && !operationInFlight {
            operationInFlight = true
            await monitor(timeout: waitSeconds)
            operationInFlight = false
        } else if phase.isActive {
            panelText = await snapshot().texts
        }
        return transferJSON()
    }

    func cancel() -> [String: Any] {
        let wasActive = phase.isActive
        closePanel()
        if wasActive {
            phase = .cancelled
            failure = nil
        }
        return ["cancelled": wasActive, "transfer": transferJSON()]
    }

    func dumpUI() async throws -> [String: Any] {
        try requireAccessibility()
        guard phase.isActive else {
            throw ToolError("No AirDrop panel is open. This tool shows the panel while a send is in progress.")
        }
        let windows = await snapshot().windows
        var lines: [String] = []
        windows.forEach { $0.dump(into: &lines) }
        return ["state": phase.rawValue, "tree": lines.joined(separator: "\n")]
    }

    // MARK: - NSSharingServiceDelegate

    nonisolated func sharingService(_ sharingService: NSSharingService, didShareItems items: [Any]) {
        Task { @MainActor in
            guard sharingService === self.service, self.phase.isActive else { return }
            self.phase = .completed
        }
    }

    nonisolated func sharingService(_ sharingService: NSSharingService,
                                    didFailToShareItems items: [Any], error: Error) {
        Task { @MainActor in
            guard sharingService === self.service, self.phase.isActive else { return }
            let error = error as NSError
            if error.domain == NSCocoaErrorDomain && error.code == NSUserCancelledError {
                self.phase = .cancelled
            } else {
                self.phase = .failed
                self.failure = error.localizedDescription
            }
        }
    }

    // MARK: - Panel lifecycle

    private func openPanel(with shareItems: [Any], descriptions: [String]) throws {
        closePanel()
        guard let service = NSSharingService(named: .sendViaAirDrop) else {
            throw ToolError("AirDrop is not available on this Mac.")
        }
        guard service.canPerform(withItems: shareItems) else {
            throw ToolError("AirDrop cannot send these items right now. Check that Wi-Fi and Bluetooth are on.")
        }
        preexistingServicePIDs = Set(NSWorkspace.shared.runningApplications
            .filter { $0.bundleIdentifier == Self.serviceBundleID }
            .map(\.processIdentifier))
        service.delegate = self
        self.service = service
        items = descriptions
        target = nil
        failure = nil
        panelText = []
        codeAttempts = 0
        recipientStatus = nil
        phase = .panelOpen
        if !PanelHiding.enabled { NSApp.activate(ignoringOtherApps: true) }
        service.perform(withItems: shareItems)
    }

    private func closePanel() {
        generation += 1
        service?.delegate = nil
        service = nil
        for window in NSApp.windows where window.className.hasPrefix("SHK") { window.close() }
    }

    private var panelIsVisible: Bool {
        NSApp.windows.contains { $0.className.hasPrefix("SHK") && $0.isVisible }
    }

    /// Processes whose windows can hold the panel's content or a code prompt:
    /// this one, plus the system's AirDrop and sharing UI helpers. AirDrop
    /// helpers that were already running belong to other apps (e.g. Finder).
    private func panelPIDs() -> [pid_t] {
        var pids = [getpid()]
        for app in NSWorkspace.shared.runningApplications {
            guard let bundleID = app.bundleIdentifier?.lowercased() else { continue }
            guard bundleID.contains("airdrop") || bundleID.hasPrefix("com.apple.sharing") else { continue }
            if preexistingServicePIDs.contains(app.processIdentifier) { continue }
            pids.append(app.processIdentifier)
        }
        return pids
    }

    private func snapshot() async -> PanelSnapshot {
        let pids = panelPIDs()
        return await onAXQueue { PanelSnapshot.capture(pids: pids) }
    }

    private func onAXQueue<T>(_ work: @escaping () -> T) async -> T {
        await withCheckedContinuation { continuation in
            AX.queue.async { continuation.resume(returning: work()) }
        }
    }

    // MARK: - Transfer monitoring

    /// Watches a transfer until it finishes, needs a code, or `timeout` passes.
    private func monitor(timeout: Double) async {
        let myGeneration = generation
        let deadline = Date().addingTimeInterval(timeout)
        var pollsWithoutPanel = 0
        while Date() < deadline, myGeneration == generation, phase == .sending {
            let current = await snapshot()
            guard myGeneration == generation, phase == .sending else { break }
            if debugLogging && current.texts != panelText { log("panel: \(current.texts.joined(separator: " | "))") }
            panelText = current.texts

            if !current.codeFields.isEmpty {
                phase = .codeRequired
                return
            }
            if let status = Self.recipientStatus(of: target, in: current.devices) { recipientStatus = status }
            if let recipientStatus, let outcome = Self.outcome(of: recipientStatus) {
                phase = outcome.phase
                failure = outcome.failure
                break
            }
            pollsWithoutPanel = panelIsVisible ? 0 : pollsWithoutPanel + 1
            if pollsWithoutPanel >= 4 {
                phase = .failed
                failure = "The AirDrop panel closed before the transfer was confirmed."
                    + (recipientStatus.map { " Last status shown: \($0)." } ?? "")
                break
            }
            try? await Task.sleep(nanoseconds: 400_000_000)
        }
        if myGeneration == generation, !phase.isActive { closePanel() }
    }

    /// The panel shows progress in the recipient's own label: "Sam’s iPhone"
    /// becomes "Sam’s iPhone, Waiting…" and then "Sam’s iPhone, Sent".
    private static func recipientStatus(of target: String?, in devices: [Device]) -> String? {
        guard let target else { return nil }
        let prefix = target + ", "
        guard let label = devices.map(\.name).first(where: { $0.hasPrefix(prefix) }) else { return nil }
        return String(label.dropFirst(prefix.count))
    }

    /// Maps a recipient status to a finished state, or nil while it is still
    /// in progress. The words are English; on other system languages the raw
    /// status is still reported so the agent can read it.
    private static func outcome(of status: String) -> (phase: Phase, failure: String?)? {
        let word = status.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".…! "))
        if word == "sent" { return (.completed, nil) }
        if word == "declined" { return (.failed, "The recipient declined the transfer.") }
        if word.contains("fail") || word.contains("cancel") || word.contains("not delivered") {
            return (.failed, "AirDrop reported: \(status)")
        }
        return nil
    }

    private func transferJSON() -> [String: Any] {
        var result: [String: Any] = ["state": phase.rawValue]
        if let target { result["device"] = target }
        if !items.isEmpty { result["items"] = items }
        if let recipientStatus { result["status_shown"] = recipientStatus }
        if let failure { result["error"] = failure }
        if phase.isActive && !panelText.isEmpty { result["panel_text"] = panelText }
        switch phase {
        case .sending:
            result["next"] = "Still in progress (the recipient may need to tap Accept). "
                + "Call airdrop_transfer_status with wait_seconds to keep waiting, or airdrop_cancel to stop."
        case .codeRequired:
            result["next"] = codeAttempts == 0
                ? "The receiving device is showing an AirDrop code. Ask the user for it, then call airdrop_submit_code."
                : "A code is being asked for again; the previous one was probably wrong. "
                    + "Ask the user to re-read the code, then call airdrop_submit_code."
        default:
            break
        }
        return result
    }

    // MARK: - Helpers

    private static let accessibilityHelp =
        "Accessibility access is needed to read and operate the AirDrop panel. Open System Settings > Privacy & "
        + "Security > Accessibility and enable the app that runs this server (for example Claude, Cursor, Terminal "
        + "or iTerm), then restart that app. A system prompt asking for this has just been shown."

    private func requireAccessibility() throws {
        guard !AX.isTrusted else { return }
        AX.requestTrust()
        throw ToolError(Self.accessibilityHelp)
    }

    private func beginOperation() throws {
        guard !operationInFlight else {
            throw ToolError("Another AirDrop operation is still running. Wait for it to return first.")
        }
        operationInFlight = true
    }

    private static func resolveItems(paths: [String]) throws -> ([Any], [String]) {
        var shareItems: [Any] = []
        var descriptions: [String] = []
        for path in paths {
            let expanded = (path as NSString).expandingTildeInPath
            guard expanded.hasPrefix("/") else { throw ToolError("Path must be absolute: \(path)") }
            guard FileManager.default.isReadableFile(atPath: expanded) else {
                throw ToolError("File does not exist or is not readable: \(expanded)")
            }
            shareItems.append(URL(fileURLWithPath: expanded))
            descriptions.append(expanded)
        }
        guard !shareItems.isEmpty else { throw ToolError("Give at least one file path to send.") }
        return (shareItems, descriptions)
    }

    /// The panel needs something to share before it will show recipients, so
    /// discovery opens it with a small note that is never sent.
    private static func discoveryPlaceholder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("AirDrop device discovery.txt")
        try Data("Placeholder used by airdrop-mcp to list nearby devices. Nothing is being sent.\n".utf8).write(to: url)
        return url
    }

    enum Match {
        case none
        case one(Device)
        case ambiguous([String])
    }

    static func match(_ query: String, in devices: [Device]) -> Match {
        let wanted = normalize(query)
        if let exact = devices.first(where: { normalize($0.name) == wanted }) { return .one(exact) }
        let partial = devices.filter {
            normalize($0.name).contains(wanted) || normalize($0.detail).contains(wanted)
        }
        switch partial.count {
        case 0: return .none
        case 1: return .one(partial[0])
        default: return .ambiguous(partial.map(\.name))
        }
    }

    /// Lowercases and folds the typographic apostrophes macOS puts in device
    /// names ("Sam’s iPhone"), so a plainly typed name still matches.
    private static func normalize(_ text: String) -> String {
        text.lowercased()
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "\u{2018}", with: "'")
            .components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
    }

    private static func enter(_ code: String, into fields: [AXNode]) {
        let characters = code.map(String.init)
        if fields.count > 1 && fields.count == characters.count {
            // One box per digit.
            for (field, character) in zip(fields, characters) {
                AX.focus(field)
                if !AX.setValue(field, character) { AX.type(character, into: field.pid) }
            }
            return
        }
        let field = fields[0]
        AX.focus(field)
        if AX.setValue(field, code) { return }
        // Secure fields read back as bullets, so equal length also counts as entered.
        if AX.string(field.element, kAXValueAttribute).count == code.count { return }
        _ = AX.setValue(field, "")
        AX.type(code, into: field.pid)
    }

    private static func defaultButton(in snapshot: PanelSnapshot) -> AXNode? {
        for window in snapshot.windows {
            guard let value = AX.attribute(window.element, kAXDefaultButtonAttribute),
                  CFGetTypeID(value) == AXUIElementGetTypeID() else { continue }
            return AXNode(element: value as! AXUIElement, pid: window.pid)
        }
        return nil
    }
}
