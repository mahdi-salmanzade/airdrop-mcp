import AppKit

let serverVersion = "0.1.0"

if CommandLine.arguments.contains("--version") {
    print("airdrop-mcp \(serverVersion)")
    exit(0)
}
if CommandLine.arguments.contains("--help") {
    print("""
    airdrop-mcp \(serverVersion): an MCP server that lets agents send files over AirDrop.

    It speaks MCP over stdio and is meant to be launched by an MCP client:
      claude mcp add airdrop -- /path/to/airdrop-mcp

    Options:
      --version   print the version
      --help      show this help
    """)
    exit(0)
}

func number(_ arguments: [String: Any], _ key: String, default fallback: Double, range: ClosedRange<Double>) -> Double {
    let value = (arguments[key] as? NSNumber)?.doubleValue ?? fallback
    return min(max(value, range.lowerBound), range.upperBound)
}

func strings(_ arguments: [String: Any], _ key: String) -> [String] {
    if let list = arguments[key] as? [String] { return list }
    if let single = arguments[key] as? String { return [single] }
    return []
}

let controller = MainActor.assumeIsolated { AirDropController() }

let tools: [Tool] = [
    Tool(
        name: "airdrop_status",
        description: "Check whether AirDrop can be used from this Mac (Accessibility permission, AirDrop "
            + "availability) and the state of the current or last transfer. Call this first if another tool fails.",
        inputSchema: ["type": "object", "properties": [String: Any]()],
        handler: { _ in await controller.status() }
    ),
    Tool(
        name: "airdrop_list_devices",
        description: "List the nearby devices this Mac can AirDrop to right now. Briefly opens the system AirDrop "
            + "panel on screen to discover them, then closes it; nothing is sent. Devices appear only while they "
            + "are unlocked, nearby and willing to receive from this Mac.",
        inputSchema: [
            "type": "object",
            "properties": [
                "wait_seconds": [
                    "type": "number",
                    "description": "How long to look for devices before returning. Default 6, max 60.",
                ],
            ],
        ],
        handler: { arguments in
            try await controller.listDevices(
                waitSeconds: number(arguments, "wait_seconds", default: 6, range: 2...60))
        }
    ),
    Tool(
        name: "airdrop_send",
        description: "Send files and/or web links to a nearby device over AirDrop. Opens the system AirDrop panel, "
            + "picks the device by name and waits for the result. Returns a state: 'completed', 'failed', "
            + "'cancelled', 'sending' (still waiting, usually for the recipient to tap Accept; poll "
            + "airdrop_transfer_status), or 'code_required' (the receiving device shows a one-time AirDrop code; "
            + "ask the user for it and call airdrop_submit_code). Only send to a device the user named or confirmed.",
        inputSchema: [
            "type": "object",
            "properties": [
                "device": [
                    "type": "string",
                    "description": "Name of the receiving device or person as shown by airdrop_list_devices. "
                        + "Case-insensitive; a unique partial name also works.",
                ],
                "paths": [
                    "type": "array", "items": ["type": "string"],
                    "description": "Absolute paths of files or folders to send.",
                ],
                "urls": [
                    "type": "array", "items": ["type": "string"],
                    "description": "http(s) links to send.",
                ],
                "device_wait_seconds": [
                    "type": "number",
                    "description": "How long to wait for the device to appear. Default 20, max 120.",
                ],
                "timeout_seconds": [
                    "type": "number",
                    "description": "How long to wait for the transfer to finish before returning 'sending'. "
                        + "Default 60, max 600.",
                ],
            ],
            "required": ["device"],
        ],
        handler: { arguments in
            guard let device = arguments["device"] as? String,
                  !device.trimmingCharacters(in: .whitespaces).isEmpty else {
                throw ToolError("'device' is required. Call airdrop_list_devices to see the available names.")
            }
            return try await controller.send(
                paths: strings(arguments, "paths"),
                urls: strings(arguments, "urls"),
                device: device,
                deviceWait: number(arguments, "device_wait_seconds", default: 20, range: 2...120),
                timeout: number(arguments, "timeout_seconds", default: 60, range: 1...600))
        }
    ),
    Tool(
        name: "airdrop_submit_code",
        description: "Enter the one-time AirDrop code when a transfer is in state 'code_required'. The code is shown "
            + "on the receiving device, so ask the user for it; never guess. Returns the transfer state afterwards.",
        inputSchema: [
            "type": "object",
            "properties": [
                "code": ["type": "string", "description": "The code shown on the receiving device."],
                "timeout_seconds": [
                    "type": "number",
                    "description": "How long to wait for the transfer to finish afterwards. Default 60, max 600.",
                ],
            ],
            "required": ["code"],
        ],
        handler: { arguments in
            let raw = (arguments["code"] as? String) ?? (arguments["code"] as? NSNumber)?.stringValue ?? ""
            let code = raw.filter { !$0.isWhitespace && $0 != "-" }
            guard !code.isEmpty else { throw ToolError("'code' is required.") }
            return try await controller.submitCode(
                code, timeout: number(arguments, "timeout_seconds", default: 60, range: 1...600))
        }
    ),
    Tool(
        name: "airdrop_transfer_status",
        description: "Get the state of the current or last transfer, optionally waiting for it to change. Use this "
            + "to keep waiting after airdrop_send returned 'sending'.",
        inputSchema: [
            "type": "object",
            "properties": [
                "wait_seconds": [
                    "type": "number",
                    "description": "Wait up to this long for the transfer to finish or ask for a code. "
                        + "Default 0 (return immediately), max 600.",
                ],
            ],
        ],
        handler: { arguments in
            await controller.waitForTransfer(
                waitSeconds: number(arguments, "wait_seconds", default: 0, range: 0...600))
        }
    ),
    Tool(
        name: "airdrop_cancel",
        description: "Cancel the transfer in progress and close the AirDrop panel.",
        inputSchema: ["type": "object", "properties": [String: Any]()],
        handler: { _ in await controller.cancel() }
    ),
    Tool(
        name: "airdrop_dump_ui",
        description: "Debugging aid: return the accessibility tree of the AirDrop panel while a send is open. Use "
            + "it when a device or code prompt is on screen but the other tools do not see it, and include the "
            + "output in bug reports.",
        inputSchema: ["type": "object", "properties": [String: Any]()],
        handler: { _ in try await controller.dumpUI() }
    ),
]

let server = MCPServer(
    name: "airdrop-mcp",
    version: serverVersion,
    instructions: "Sends files and links from this Mac to nearby Apple devices over AirDrop by driving the system "
        + "AirDrop panel, which appears on screen while a tool runs. Typical flow: airdrop_list_devices, then "
        + "airdrop_send. If the result state is 'code_required', ask the user for the code shown on the receiving "
        + "device and call airdrop_submit_code. If it is 'sending', the recipient probably has to tap Accept: "
        + "poll airdrop_transfer_status. Requires macOS Accessibility permission; airdrop_status explains how to "
        + "grant it.",
    tools: tools
)

// The AirDrop panel is AppKit UI, so the process runs as a windowless app:
// no Dock icon, no menu bar, just a run loop for the panel to live on.
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
server.start(onEOF: { exit(0) })
app.run()
