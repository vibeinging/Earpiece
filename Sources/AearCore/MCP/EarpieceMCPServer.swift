import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Standard Model Context Protocol (MCP) JSON-RPC 2.0 stdio server exposing Earpiece's
/// local meeting database, live transcript, speaker index, todos, notes, and macOS
/// Calendar / Reminders tools to external agents such as Codex, Claude Code, and Cursor.
public final class EarpieceMCPServer: Sendable {
    public let tools: [any PiAgentTool]
    public let serverName: String
    public let serverVersion: String
    private let toolByName: [String: any PiAgentTool]

    public init(
        tools: [any PiAgentTool],
        serverName: String = "earpiece",
        serverVersion: String = "0.2.1"
    ) {
        self.tools = tools
        self.serverName = serverName
        self.serverVersion = serverVersion
        self.toolByName = Dictionary(uniqueKeysWithValues: tools.map { ($0.name, $0) })
    }

    public static func makeDefault(
        store: Store,
        liveSnapshotURL: URL? = nil,
        serverVersion: String = "0.2.1"
    ) -> EarpieceMCPServer {
        EarpieceMCPServer(
            tools: PiAgentToolRegistry.mcpTools(store: store, liveSnapshotURL: liveSnapshotURL),
            serverName: "earpiece",
            serverVersion: serverVersion
        )
    }

    /// Processes a single JSON-RPC 2.0 payload (single object or batch array) and returns
    /// serialized JSON response bytes, or `nil` for notifications that require no response.
    public func handleMessageData(_ data: Data) async -> Data? {
        guard let decoded = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            return encodeJSON(errorResponse(id: .null, code: -32700, message: "Parse error: invalid JSON"))
        }
        switch decoded {
        case .object(let request):
            guard let response = await handleSingleRequest(request) else { return nil }
            return encodeJSON(response)
        case .array(let batch):
            guard !batch.isEmpty else {
                return encodeJSON(errorResponse(id: .null, code: -32600, message: "Invalid Request: empty batch"))
            }
            var responses: [JSONValue] = []
            for item in batch {
                if case .object(let req) = item {
                    if let res = await handleSingleRequest(req) {
                        responses.append(res)
                    }
                } else {
                    responses.append(errorResponse(id: .null, code: -32600, message: "Invalid Request"))
                }
            }
            return responses.isEmpty ? nil : encodeJSON(.array(responses))
        default:
            return encodeJSON(errorResponse(id: .null, code: -32600, message: "Invalid Request"))
        }
    }

    private func handleSingleRequest(_ request: [String: JSONValue]) async -> JSONValue? {
        let id = request["id"]
        guard let method = request["method"]?.stringValue else {
            guard let id else { return nil }
            return errorResponse(id: id, code: -32600, message: "Invalid Request: missing method")
        }

        // JSON-RPC 2.0 notifications omit `id` and must never receive a response.
        guard let id else {
            return nil
        }

        let params = request["params"]?.objectValue ?? [:]

        switch method {
        case "initialize":
            let requested = params["protocolVersion"]?.stringValue ?? ""
            let negotiated = (requested.hasPrefix("2024-") || requested.hasPrefix("2025-")) ? requested : "2024-11-05"
            let result: JSONValue = .object([
                "protocolVersion": .string(negotiated),
                "capabilities": .object([
                    "tools": .object(["listChanged": .bool(false)]),
                ]),
                "serverInfo": .object([
                    "name": .string(serverName),
                    "version": .string(serverVersion),
                ]),
                "instructions": .string(
                    "Earpiece (耳返) local macOS meeting memory & assistant MCP server. Use read_live_transcript for active calls, search_meetings / read_meeting / search_by_speaker for recorded meetings, manage_todos / manage_notes / update_meeting_summary to organize Earpiece data, and calendar / schedule_reminder for macOS Calendar and Apple Reminders."
                ),
            ])
            return successResponse(id: id, result: result)

        case "ping":
            return successResponse(id: id, result: .object([:]))

        case "tools/list":
            let list: [JSONValue] = tools.map { tool in
                .object([
                    "name": .string(tool.name),
                    "description": .string(tool.definition.description),
                    "inputSchema": .object(tool.definition.parameters),
                ])
            }
            return successResponse(id: id, result: .object(["tools": .array(list)]))

        case "tools/call":
            guard let toolName = params["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !toolName.isEmpty else {
                return errorResponse(id: id, code: -32602, message: "Invalid params: missing tool 'name'")
            }
            guard let tool = toolByName[toolName] else {
                return errorResponse(id: id, code: -32602, message: "Unknown tool '\(toolName)'")
            }
            let args = params["arguments"]?.objectValue ?? [:]
            let execResult = await tool.execute(arguments: args)
            let result: JSONValue = .object([
                "content": .array([
                    .object([
                        "type": .string("text"),
                        "text": .string(execResult.content),
                    ]),
                ]),
                "isError": .bool(execResult.isError),
            ])
            return successResponse(id: id, result: result)

        case "resources/list":
            return successResponse(id: id, result: .object(["resources": .array([])]))

        case "prompts/list":
            return successResponse(id: id, result: .object(["prompts": .array([])]))

        default:
            return errorResponse(id: id, code: -32601, message: "Method not found: \(method)")
        }
    }

    private func successResponse(id: JSONValue, result: JSONValue) -> JSONValue {
        .object([
            "jsonrpc": .string("2.0"),
            "id": id,
            "result": result,
        ])
    }

    private func errorResponse(id: JSONValue, code: Int64, message: String) -> JSONValue {
        .object([
            "jsonrpc": .string("2.0"),
            "id": id,
            "error": .object([
                "code": .int(code),
                "message": .string(message),
            ]),
        ])
    }

    private func encodeJSON(_ value: JSONValue) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return (try? encoder.encode(value)) ?? Data("{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32603,\"message\":\"Encoding failure\"}}".utf8)
    }

    #if os(macOS)
    /// Runs a blocking stdio MCP loop until EOF on stdin.
    /// Automatically supports both standard newline-delimited JSON-RPC 2.0 frames (used by Codex,
    /// Claude Code, Cursor, official MCP SDKs) and `Content-Length:` LSP-style framing.
    public func runStdio() async {
        // Ensure stdin/stdout operate cleanly without stdio buffering lag.
        setbuf(stdout, nil)
        let stdinFD = STDIN_FILENO
        let stdoutHandle = FileHandle.standardOutput

        var reader = StdioFrameReader(fd: stdinFD)
        while let frame = reader.nextFrame() {
            if let responseData = await handleMessageData(frame.payload) {
                if frame.usedContentLength {
                    let header = "Content-Length: \(responseData.count)\r\n\r\n"
                    stdoutHandle.write(Data(header.utf8))
                    stdoutHandle.write(responseData)
                } else {
                    var line = responseData
                    line.append(0x0A) // '\n'
                    stdoutHandle.write(line)
                }
            }
        }
    }

    /// Runs `runStdio()` synchronously from a non-async CLI `main()` entry point.
    public func runStdioBlocking() {
        let semaphore = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) {
            await self.runStdio()
            semaphore.signal()
        }
        semaphore.wait()
    }
    #endif
}

#if os(macOS)
private struct StdioFrameReader {
    let fd: Int32
    private var buffer = Data()
    private var eof = false

    init(fd: Int32) {
        self.fd = fd
    }

    mutating func nextFrame() -> (payload: Data, usedContentLength: Bool)? {
        while true {
            // Skip leading whitespace / blank lines between frames
            while let first = buffer.first, first == 0x20 || first == 0x09 || first == 0x0D || first == 0x0A {
                buffer.removeFirst()
            }

            // Detect Content-Length header framing
            if buffer.count >= 15,
               let prefix = String(data: buffer.prefix(15), encoding: .utf8),
               prefix.lowercased() == "content-length:" {
                let crlfSep = Data([0x0D, 0x0A, 0x0D, 0x0A])
                let lfSep = Data([0x0A, 0x0A])
                let headerRange = buffer.range(of: crlfSep) ?? buffer.range(of: lfSep)
                if let range = headerRange {
                    let headerData = buffer.subdata(in: buffer.startIndex..<range.lowerBound)
                    let headerText = String(decoding: headerData, as: UTF8.self)
                    var contentLength: Int?
                    for line in headerText.split(whereSeparator: \.isNewline) {
                        let parts = line.split(separator: ":", maxSplits: 1)
                        if parts.count == 2 && parts[0].trimmingCharacters(in: .whitespaces).lowercased() == "content-length" {
                            contentLength = Int(parts[1].trimmingCharacters(in: .whitespaces))
                        }
                    }
                    guard let len = contentLength, len >= 0 else {
                        buffer.removeSubrange(buffer.startIndex..<range.upperBound)
                        continue
                    }
                    let bodyStart = range.upperBound
                    while buffer.count - buffer.distance(from: buffer.startIndex, to: bodyStart) < len {
                        if !readMore() { return nil }
                    }
                    let bodyEnd = buffer.index(bodyStart, offsetBy: len)
                    let payload = buffer.subdata(in: bodyStart..<bodyEnd)
                    buffer.removeSubrange(buffer.startIndex..<bodyEnd)
                    return (payload, true)
                }
            } else if let nl = buffer.firstIndex(of: 0x0A) {
                var lineData = buffer.subdata(in: buffer.startIndex..<nl)
                buffer.removeSubrange(buffer.startIndex...nl)
                if lineData.last == 0x0D { lineData.removeLast() }
                if !lineData.isEmpty {
                    return (lineData, false)
                }
                continue
            } else if eof {
                if !buffer.isEmpty {
                    let tail = buffer
                    buffer.removeAll()
                    return (tail, false)
                }
                return nil
            }

            if !readMore() {
                if !buffer.isEmpty {
                    let tail = buffer
                    buffer.removeAll()
                    return (tail, false)
                }
                return nil
            }
        }
    }

    private mutating func readMore() -> Bool {
        if eof { return false }
        var chunk = [UInt8](repeating: 0, count: 4096)
        let n = Darwin.read(fd, &chunk, chunk.count)
        if n > 0 {
            buffer.append(contentsOf: chunk[0..<n])
            return true
        }
        eof = true
        return false
    }
}
#endif
