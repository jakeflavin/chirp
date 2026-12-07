import Foundation

/// What a tool returns: text for the agent to read, the same as structured data when the tool has an
/// output schema, or an error the agent can read.
public struct ToolResult: Equatable, Sendable {
    public var text: String
    public var structured: JSON?
    public var isError: Bool

    public init(text: String, structured: JSON? = nil, isError: Bool = false) {
        self.text = text
        self.structured = structured
        self.isError = isError
    }

    /// Structured data, with the same data as text for clients that read only text.
    public static func data(_ value: JSON) -> ToolResult { ToolResult(text: value.line(), structured: value) }
    public static func error(_ text: String) -> ToolResult { ToolResult(text: text, isError: true) }

    var json: JSON {
        var result: [String: JSON] = [
            "content": [["type": "text", "text": .string(text)]],
            "isError": .bool(isError),
        ]
        if let structured, !isError { result["structuredContent"] = structured }
        return .object(result)
    }
}

/// One MCP connection: the lifecycle, the tool list and tool calls (JSON-RPC 2.0, one message per line).
/// Answers `initialize` (the 2025 versions) and `server/discover` (2026-07-28). It is told which tools
/// are offered at each request, so a feature switched off while connected drops its tools at once.
public struct MCPSession: Sendable {
    public static let supportedVersions = ["2026-07-28", "2025-11-25", "2025-06-18", "2025-03-26"]
    public static let instructions = """
        Chirp is a dictation, meetings, notes and reading app on this Mac. Everything it does runs on the Mac. \
        Use search, then get_item, to find what the person said, wrote or recorded. Only the kinds the person \
        shares with agents are visible. Transcribing and summarizing can take minutes: a call still running after \
        about 20 seconds returns a job to check with get_job. Recording and reading aloud ask the person to \
        Allow it on screen each time, and they may say no.
        """

    /// The agent's own name from its client info, shown in questions and the activity list.
    public private(set) var agentName = "An agent"
    private let version: String

    public init(appVersion: String) {
        version = appVersion
    }

    public enum Action: Equatable, Sendable {
        /// Send this line back.
        case reply(JSON)
        /// Nothing to send.
        case none
        /// Run the tool, then send `reply(id:result:)`. `progress` is the agent's progress token, if it
        /// asked for progress.
        case callTool(id: JSON, name: String, arguments: JSON, agent: String, progress: JSON?)
        /// The agent no longer wants the answer to this request.
        case cancel(requestID: JSON)
    }

    public mutating func handle(_ message: JSON, tools: [AgentTool]) -> Action {
        guard case .object = message, let method = message["method"]?.string else {
            // A response to something we sent; Chirp sends no requests, so there is nothing to do.
            if message["id"] != nil, message["method"] == nil { return .none }
            return .reply(Self.error(id: message["id"] ?? .null, code: -32600, message: "Invalid request"))
        }
        let id = message["id"]
        let params = message["params"] ?? [:]
        if let name = params["clientInfo"]?["name"]?.string ?? params["_meta"]?["io.modelcontextprotocol/clientInfo"]?["name"]?.string,
            !name.trimmingCharacters(in: .whitespaces).isEmpty {
            agentName = String(name.prefix(60))
        }
        guard let id else {
            if method == "notifications/cancelled", let request = params["requestId"] { return .cancel(requestID: request) }
            return .none
        }
        if let requested = params["_meta"]?["io.modelcontextprotocol/protocolVersion"]?.string,
            !Self.supportedVersions.contains(requested) {
            return .reply(.object([
                "jsonrpc": "2.0", "id": id,
                "error": ["code": -32022, "message": "Unsupported protocol version",
                          "data": ["supported": .array(Self.supportedVersions.map { .string($0) }), "requested": .string(requested)]],
            ]))
        }

        switch method {
        case "initialize":
            let asked = params["protocolVersion"]?.string ?? "2025-06-18"
            let chosen = Self.supportedVersions.contains(asked) ? asked : "2025-11-25"
            return .reply(Self.result(id: id, [
                "protocolVersion": .string(chosen),
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": "chirp", "title": "Chirp", "version": .string(version)],
                "instructions": .string(Self.instructions),
            ]))
        case "server/discover":
            return .reply(Self.result(id: id, [
                "resultType": "complete",
                "supportedVersions": .array(Self.supportedVersions.map { .string($0) }),
                "capabilities": ["tools": [:]],
                "_meta": ["io.modelcontextprotocol/serverInfo": ["name": "chirp", "title": "Chirp", "version": .string(version)]],
                "instructions": .string(Self.instructions),
            ]))
        case "ping":
            return .reply(Self.result(id: id, [:]))
        case "tools/list":
            return .reply(Self.result(id: id, ["tools": .array(tools.map(\.json))]))
        case "tools/call":
            guard let name = params["name"]?.string, tools.contains(where: { $0.name == name }) else {
                return .reply(Self.error(id: id, code: -32602, message: "Unknown tool, or its feature is switched off in Chirp"))
            }
            let arguments = params["arguments"] ?? [:]
            guard arguments.object != nil else { return .reply(Self.error(id: id, code: -32602, message: "Arguments must be an object")) }
            return .callTool(id: id, name: name, arguments: arguments, agent: agentName, progress: params["_meta"]?["progressToken"])
        default:
            return .reply(Self.error(id: id, code: -32601, message: "Method not found"))
        }
    }

    public static func reply(id: JSON, result: ToolResult) -> JSON {
        Self.result(id: id, result.json)
    }

    /// A progress notification for a call that asked for progress.
    public static func progress(token: JSON, done: Double, total: Double?, message: String?) -> JSON {
        var params: [String: JSON] = ["progressToken": token, "progress": .double(done)]
        if let total { params["total"] = .double(total) }
        if let message { params["message"] = .string(message) }
        return ["jsonrpc": "2.0", "method": "notifications/progress", "params": .object(params)]
    }

    static func result(id: JSON, _ result: JSON) -> JSON {
        ["jsonrpc": "2.0", "id": id, "result": result]
    }

    static func error(id: JSON, code: Int, message: String) -> JSON {
        ["jsonrpc": "2.0", "id": id, "error": ["code": .int(code), "message": .string(message)]]
    }
}
