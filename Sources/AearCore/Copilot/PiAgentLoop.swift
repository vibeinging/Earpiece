import Foundation

public enum PiAgentEvent: Equatable, Sendable {
    case textDelta(String)
    case toolStart(id: String, name: String, argumentSummary: String)
    case toolEnd(id: String, name: String, isError: Bool, summary: String, citations: [String], durationMS: Int64)
    case turnEnd(turnIndex: Int, finishReason: String?, toolCallCount: Int)
}

public struct PiAgentRunResult: Equatable, Sendable {
    public var finalText: String
    public var appendedMessages: [LLMChatMessage]
    public var citations: [String]
    public var toolSteps: [CopilotToolStep]
    public var turnCount: Int
    public var wasCancelled: Bool

    public init(
        finalText: String,
        appendedMessages: [LLMChatMessage],
        citations: [String],
        toolSteps: [CopilotToolStep],
        turnCount: Int,
        wasCancelled: Bool
    ) {
        self.finalText = finalText
        self.appendedMessages = appendedMessages
        self.citations = citations
        self.toolSteps = toolSteps
        self.turnCount = turnCount
        self.wasCancelled = wasCancelled
    }
}

/// Pure-Swift Mini-Pi Agent Loop modeled directly after `earendil-works/pi` (`packages/agent/src/agent-loop.ts`).
///
/// Key properties:
/// - **Unbounded by default** (`maxTurns == nil`): the model decides how many tool steps to run
///   until it produces a turn without tool calls, or the user cancels the task.
/// - **`finish_reason == "length"` protection**: never executes potentially truncated tool-call JSON;
///   returns `isError = true` tool results so the model can recover on the next turn.
/// - **Non-throwing tool execution**: unknown tools, malformed JSON arguments, and sandbox denials
///   are fed back to the model as error tool messages rather than aborting the loop.
public enum PiAgentLoop {
    public static func run(
        systemPrompt: String,
        history: [LLMChatMessage] = [],
        userMessage: String,
        tools: [any PiAgentTool],
        settings: LLMSettings,
        apiKey: String?,
        modelOverride: String? = nil,
        maxTurns: Int? = nil,
        temperature: Double = 0.2,
        maxTokens: Int = 4096,
        timeoutSeconds: TimeInterval = 60,
        streamingTransport: LLMStreamingTransport = URLSessionLLMStreamingTransport(),
        onEvent: (@Sendable (PiAgentEvent) async -> Void)? = nil
    ) async throws -> PiAgentRunResult {
        let toolByName = Dictionary(uniqueKeysWithValues: tools.map { ($0.name, $0) })
        let definitions = tools.map(\.definition)

        var workingMessages: [LLMChatMessage] = [.system(systemPrompt)] + history + [.user(userMessage)]
        var appendedMessages: [LLMChatMessage] = [.user(userMessage)]
        var allCitations: [String] = []
        var seenCitations = Set<String>()
        var allToolSteps: [CopilotToolStep] = []
        var displayText = ""
        var turnIndex = 0
        var hasMoreToolCalls = true

        while hasMoreToolCalls {
            if Task.isCancelled {
                return PiAgentRunResult(
                    finalText: displayText,
                    appendedMessages: appendedMessages,
                    citations: allCitations,
                    toolSteps: allToolSteps,
                    turnCount: turnIndex,
                    wasCancelled: true
                )
            }
            if let maxTurns, turnIndex >= maxTurns {
                break
            }
            turnIndex += 1

            // If a prior turn emitted prose before tool calls, add a clean visual break before the next turn's text.
            let needsSeparatorBox = LockedFlag(!displayText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            let deltaAccumulator = LockedString()

            let turn: LLMAssistantTurn
            do {
                // Buffer text deltas synchronously from URLSession stream and forward in order after or via task-safe bridge.
                let (deltaStream, deltaContinuation) = AsyncStream<String>.makeStream()
                let consumerTask = Task {
                    for await delta in deltaStream {
                        if needsSeparatorBox.consumeIfTrue() {
                            deltaAccumulator.append("\n\n")
                            await onEvent?(.textDelta("\n\n"))
                        }
                        deltaAccumulator.append(delta)
                        await onEvent?(.textDelta(delta))
                    }
                }

                defer {
                    deltaContinuation.finish()
                }

                turn = try await LLMClient.streamAgentTurn(
                    settings: settings,
                    apiKey: apiKey,
                    modelOverride: modelOverride,
                    messages: workingMessages,
                    tools: definitions,
                    temperature: temperature,
                    maxTokens: maxTokens,
                    timeoutSeconds: timeoutSeconds,
                    streamingTransport: streamingTransport,
                    onTextDelta: { delta in
                        deltaContinuation.yield(delta)
                    }
                )
                deltaContinuation.finish()
                await consumerTask.value
            } catch is CancellationError {
                displayText += deltaAccumulator.value
                return PiAgentRunResult(
                    finalText: displayText,
                    appendedMessages: appendedMessages,
                    citations: allCitations,
                    toolSteps: allToolSteps,
                    turnCount: turnIndex,
                    wasCancelled: true
                )
            }

            displayText += deltaAccumulator.value

            let assistantMsg = LLMChatMessage.assistant(content: turn.content, toolCalls: turn.toolCalls)
            workingMessages.append(assistantMsg)
            appendedMessages.append(assistantMsg)

            await onEvent?(.turnEnd(turnIndex: turnIndex, finishReason: turn.finishReason, toolCallCount: turn.toolCalls.count))

            guard !turn.toolCalls.isEmpty else {
                hasMoreToolCalls = false
                break
            }

            // Upstream pi safeguard: if the model hit the output token limit (`length`),
            // tool call arguments may be truncated JSON — do not execute them.
            if turn.finishReason?.lowercased() == "length" {
                for call in turn.toolCalls {
                    let argSummary = summarizeArguments(toolName: call.name, rawJSON: call.argumentsJSON)
                    await onEvent?(.toolStart(id: call.id, name: call.name, argumentSummary: argSummary))
                    let errorText = "Error: tool call '\(call.name)' was not executed because the model hit the output length limit (finish_reason=length) and arguments may be truncated. Please retry with shorter arguments or fewer simultaneous tool calls."
                    let summary = "参数被截断，等待模型重试"
                    allToolSteps.append(CopilotToolStep(
                        id: call.id, toolName: call.name, argumentSummary: argSummary,
                        resultSummary: summary, status: .error, durationMS: 0
                    ))
                    await onEvent?(.toolEnd(id: call.id, name: call.name, isError: true, summary: summary, citations: [], durationMS: 0))
                    let toolMsg = LLMChatMessage.tool(toolCallID: call.id, name: call.name, content: errorText)
                    workingMessages.append(toolMsg)
                    appendedMessages.append(toolMsg)
                }
                continue
            }

            // Execute each requested tool call sequentially, feeding results back to the model.
            for call in turn.toolCalls {
                if Task.isCancelled {
                    return PiAgentRunResult(
                        finalText: displayText,
                        appendedMessages: appendedMessages,
                        citations: allCitations,
                        toolSteps: allToolSteps,
                        turnCount: turnIndex,
                        wasCancelled: true
                    )
                }

                let argSummary = summarizeArguments(toolName: call.name, rawJSON: call.argumentsJSON)
                await onEvent?(.toolStart(id: call.id, name: call.name, argumentSummary: argSummary))

                // The UI callback can suspend while the user stops the chat.
                if Task.isCancelled { break }
                let startNS = DispatchTime.now().uptimeNanoseconds
                let result = await executeCall(call, toolByName: toolByName)
                let durationMS = Int64((DispatchTime.now().uptimeNanoseconds - startNS) / 1_000_000)

                for cite in result.citations where seenCitations.insert(cite).inserted {
                    allCitations.append(cite)
                }

                let step = CopilotToolStep(
                    id: call.id,
                    toolName: call.name,
                    argumentSummary: argSummary,
                    resultSummary: result.summary.isEmpty ? (result.isError ? "执行失败" : "完成") : result.summary,
                    status: result.isError ? .error : .succeeded,
                    durationMS: durationMS
                )
                allToolSteps.append(step)

                await onEvent?(.toolEnd(
                    id: call.id,
                    name: call.name,
                    isError: result.isError,
                    summary: step.resultSummary,
                    citations: result.citations,
                    durationMS: durationMS
                ))

                let wireContent = result.isError ? "Error: \(result.content)" : result.content
                let toolMsg = LLMChatMessage.tool(toolCallID: call.id, name: call.name, content: wireContent)
                workingMessages.append(toolMsg)
                appendedMessages.append(toolMsg)
            }
        }

        return PiAgentRunResult(
            finalText: displayText,
            appendedMessages: appendedMessages,
            citations: allCitations,
            toolSteps: allToolSteps,
            turnCount: turnIndex,
            wasCancelled: Task.isCancelled
        )
    }

    private static func executeCall(
        _ call: LLMToolCall,
        toolByName: [String: any PiAgentTool]
    ) async -> PiToolExecutionResult {
        guard let tool = toolByName[call.name] else {
            let available = toolByName.keys.sorted().joined(separator: ", ")
            return PiToolExecutionResult(
                content: "Unknown tool '\(call.name)'. Available tools: \(available).",
                isError: true,
                summary: "未知工具 \(call.name)"
            )
        }
        guard let args = JSONValue.decodeObject(from: call.argumentsJSON) else {
            return PiToolExecutionResult(
                content: "Invalid JSON arguments for tool '\(call.name)': \(call.argumentsJSON.prefix(200))",
                isError: true,
                summary: "参数解析失败"
            )
        }
        return await tool.execute(arguments: args)
    }

    /// Produces a short human-readable summary of a tool call's arguments for the HUD trace pill.
    public static func summarizeArguments(toolName: String, rawJSON: String) -> String {
        guard let args = JSONValue.decodeObject(from: rawJSON) else {
            return String(rawJSON.prefix(36))
        }
        switch toolName {
        case "read":
            let path = args["path"]?.stringValue ?? ""
            if let offset = args["offset"]?.intValue, offset > 1 {
                return "\(shortPath(path)):\(offset)"
            }
            return shortPath(path)
        case "grep":
            let pattern = args["pattern"]?.stringValue ?? ""
            if let path = args["path"]?.stringValue, !path.isEmpty {
                return "\"\(pattern.prefix(24))\" in \(shortPath(path))"
            }
            return "\"\(pattern.prefix(28))\""
        case "find":
            return args["pattern"]?.stringValue.map { String($0.prefix(32)) } ?? ""
        case "ls":
            let path = args["path"]?.stringValue ?? "."
            return path.isEmpty ? "." : shortPath(path)
        case "git":
            let sub = args["subcommand"]?.stringValue ?? ""
            let extra = args["args"]?.arrayValue?.compactMap(\.stringValue).prefix(2).joined(separator: " ") ?? ""
            return extra.isEmpty ? sub : "\(sub) \(extra)"
        case "search_meetings":
            let query = args["query"]?.stringValue ?? ""
            return query.isEmpty ? "近期会议" : "\"\(query.prefix(24))\""
        case "read_meeting":
            let day = args["day"]?.stringValue ?? ""
            return day
        case "read_live_transcript":
            if let mins = args["minutes"]?.intValue { return "近 \(mins) 分钟" }
            return "实时语音"
        case "search_by_speaker":
            let speaker = args["speaker"]?.stringValue ?? ""
            return speaker.isEmpty ? "发言人列表" : speaker
        case "manage_notes":
            return args["action"]?.stringValue ?? ""
        case "update_meeting_summary":
            return args["day"]?.stringValue ?? "更新纪要"
        case "calendar":
            let action = args["action"]?.stringValue ?? ""
            let day = args["day"]?.stringValue ?? ""
            return day.isEmpty ? action : "\(action) · \(day)"
        case "schedule_reminder":
            let action = args["action"]?.stringValue ?? ""
            if let title = args["title"]?.stringValue, !title.isEmpty {
                return "\(action) · \(title.prefix(18))"
            }
            return action
        case "manage_todos":
            let action = args["action"]?.stringValue ?? ""
            if action == "add" {
                if let items = args["items"]?.arrayValue, !items.isEmpty {
                    return "add · \(items.count) 条"
                }
                if let task = args["task"]?.stringValue {
                    return "add · \(task.prefix(20))"
                }
            }
            return action
        default:
            return String(rawJSON.prefix(32))
        }
    }

    private static func shortPath(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 36 else { return trimmed }
        let parts = trimmed.split(separator: "/")
        if parts.count >= 2 {
            return "…/\(parts[parts.count - 2])/\(parts[parts.count - 1])"
        }
        return String(trimmed.suffix(36))
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool

    init(_ value: Bool) { self.value = value }

    func consumeIfTrue() -> Bool {
        lock.withLock {
            guard value else { return false }
            value = false
            return true
        }
    }
}

private final class LockedString: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = ""

    var value: String { lock.withLock { storage } }

    func append(_ part: String) {
        lock.withLock { storage += part }
    }
}
