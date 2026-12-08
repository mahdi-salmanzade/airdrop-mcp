import Foundation

/// A tool exposed over MCP. The handler returns a JSON-serialisable dictionary,
/// or throws a `ToolError` whose message is shown to the agent.
struct Tool {
    let name: String
    let description: String
    let inputSchema: [String: Any]
    let handler: ([String: Any]) async throws -> [String: Any]
}

struct ToolError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

/// Minimal MCP server speaking newline-delimited JSON-RPC 2.0 over stdio.
/// Only the tools capability is implemented; that is all this server needs.
final class MCPServer {
    static let supportedProtocolVersions = ["2025-06-18", "2025-03-26", "2024-11-05"]

    private let name: String
    private let version: String
    private let instructions: String
    private let tools: [Tool]
    private let outputLock = NSLock()

    init(name: String, version: String, instructions: String, tools: [Tool]) {
        self.name = name
        self.version = version
        self.instructions = instructions
        self.tools = tools
    }

    /// Reads stdin on a background thread until EOF, then calls `onEOF`.
    func start(onEOF: @escaping () -> Void) {
        let thread = Thread { [self] in
            while let line = readLine(strippingNewline: true) {
                if line.trimmingCharacters(in: .whitespaces).isEmpty { continue }
                handle(line: line)
            }
            onEOF()
        }
        thread.name = "mcp-stdin"
        thread.start()
    }

    private func handle(line: String) {
        guard let data = line.data(using: .utf8),
              let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            send(["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32700, "message": "Parse error"]])
            return
        }
        let id = message["id"]
        guard let method = message["method"] as? String else { return }  // a response; nothing to do
        let params = message["params"] as? [String: Any] ?? [:]

        guard let id else { return }  // notification: no reply expected

        switch method {
        case "initialize":
            let requested = params["protocolVersion"] as? String ?? ""
            let negotiated = Self.supportedProtocolVersions.contains(requested)
                ? requested : Self.supportedProtocolVersions[0]
            reply(id, [
                "protocolVersion": negotiated,
                "capabilities": ["tools": [String: Any]()],
                "serverInfo": ["name": name, "version": version],
                "instructions": instructions,
            ])
        case "ping":
            reply(id, [String: Any]())
        case "tools/list":
            reply(id, ["tools": tools.map {
                ["name": $0.name, "description": $0.description, "inputSchema": $0.inputSchema] as [String: Any]
            }])
        case "tools/call":
            let toolName = params["name"] as? String ?? ""
            let arguments = params["arguments"] as? [String: Any] ?? [:]
            guard let tool = tools.first(where: { $0.name == toolName }) else {
                fail(id, code: -32602, message: "Unknown tool: \(toolName)")
                return
            }
            Task {
                do {
                    let result = try await tool.handler(arguments)
                    self.reply(id, ["content": [["type": "text", "text": Self.json(result)]], "isError": false])
                } catch let error as ToolError {
                    self.reply(id, ["content": [["type": "text", "text": error.message]], "isError": true])
                } catch {
                    self.reply(id, ["content": [["type": "text", "text": "\(error)"]], "isError": true])
                }
            }
        default:
            fail(id, code: -32601, message: "Method not found: \(method)")
        }
    }

    private func reply(_ id: Any, _ result: [String: Any]) {
        send(["jsonrpc": "2.0", "id": id, "result": result])
    }

    private func fail(_ id: Any, code: Int, message: String) {
        send(["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]])
    }

    private func send(_ object: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]) else { return }
        outputLock.lock()
        defer { outputLock.unlock() }
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data([0x0A]))
    }

    static func json(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(
            withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
              let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }
}

/// Set AIRDROP_MCP_DEBUG=1 to log what the panel shows as a transfer progresses.
let debugLogging = ProcessInfo.processInfo.environment["AIRDROP_MCP_DEBUG"] != nil

func log(_ message: String) {
    FileHandle.standardError.write(Data("[airdrop-mcp] \(message)\n".utf8))
}
