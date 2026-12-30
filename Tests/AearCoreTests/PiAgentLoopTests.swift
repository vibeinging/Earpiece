import Foundation
import XCTest
@testable import AearCore

final class PiAgentLoopTests: XCTestCase {
    private let settings = LLMSettings(enabled: true, preset: .ollama, copilotModel: "qwen2.5:7b")

    /// Scripted streaming transport supporting multi-turn tool calls, finish_reason overrides, and request capture.
    private actor ScriptedAgentTransport: LLMStreamingTransport {
        struct ScriptedTurn: Sendable {
            var events: [LLMStreamEvent]
            var holdUntilCancelled: Bool = false
            var error: Error? = nil
        }

        var turns: [ScriptedTurn]
        var capturedRequests: [URLRequest] = []
        private var nextIndex = 0

        init(_ turns: [ScriptedTurn]) {
            self.turns = turns
        }

        func stream(_ request: URLRequest) async throws -> AsyncThrowingStream<String, Error> {
            let events = try await streamEvents(request)
            return AsyncThrowingStream { cont in
                Task {
                    do {
                        for try await event in events {
                            if case .textDelta(let s) = event { cont.yield(s) }
                        }
                        cont.finish()
                    } catch {
                        cont.finish(throwing: error)
                    }
                }
            }
        }

        func streamEvents(_ request: URLRequest) async throws -> AsyncThrowingStream<LLMStreamEvent, Error> {
            capturedRequests.append(request)
            let idx = nextIndex
            nextIndex += 1
            let scripted = idx < turns.count ? turns[idx] : ScriptedTurn(events: [.textDelta("fallback"), .finish(reason: "stop")])
            if let error = scripted.error {
                throw error
            }
            return AsyncThrowingStream { cont in
                for event in scripted.events {
                    cont.yield(event)
                }
                if !scripted.holdUntilCancelled {
                    cont.finish()
                }
            }
        }
    }

    private func makeTempWorkspace() throws -> URL {
        let root = URL(fileURLWithPath: "/tmp/earpiece-pi-agent-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Sources"), withIntermediateDirectories: true)
        try "# Project Instructions\nAlways verify retry backoff in RateLimiter.swift.".write(
            to: root.appendingPathComponent("AGENTS.md"), atomically: true, encoding: .utf8
        )
        try """
        import Foundation

        public struct RateLimiter {
            public static let maxRetries = 5
            public static let backoffMS = 250
        }
        """.write(to: root.appendingPathComponent("Sources/RateLimiter.swift"), atomically: true, encoding: .utf8)
        try "SECRET_API_KEY=do_not_expose".write(
            to: root.appendingPathComponent(".env"), atomically: true, encoding: .utf8
        )
        return root
    }

    private func makeTempStore(at root: URL) throws -> (Store, String, Int64) {
        let store = try Store(url: root.appendingPathComponent("meetings.sqlite3"))
        let startMS = DayTime.nowMS() - 3_600_000
        let day = DayTime.dayKey(forMS: startMS)
        var chunk = ChunkRecord(startMS: startMS, durationMS: 60_000, day: day,
                                filePath: root.appendingPathComponent("c1.m4a").path, byteCount: 100)
        try store.insertChunk(&chunk)
        try store.saveDraftSegments([
            SegmentRecord(chunkID: chunk.id, startMS: startMS, endMS: startMS + 4000, day: day,
                          text: "上次压测确认 RateLimiter 重试次数改为 5 次", speakerLabel: "张三"),
            SegmentRecord(chunkID: chunk.id, startMS: startMS + 5000, endMS: startMS + 9000, day: day,
                          text: "好的，退避间隔 250 毫秒保持不变", speakerLabel: "我"),
        ], forChunkID: chunk.id)
        try store.upsertConversationSummary(.init(
            day: day, conversationStartMS: startMS, conversationEndMS: startMS + 9000,
            title: "限流压测评审", summary: "确认 RateLimiter 最大重试 5 次，退避 250ms。",
            keyPoints: ["maxRetries=5", "backoffMS=250"], actionItems: [], model: "mock"
        ))
        return (store, day, startMS)
    }

    // 1. Exact upstream pi system prompt structure & AGENTS.md project context loading
    func testPiSystemPromptMatchesUpstreamStructure() throws {
        let root = try makeTempWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }
        let indexer = WorkspaceIndexer()
        _ = indexer.index(profile: .init(name: "Test", folderPaths: [root.path]))
        let tools = PiAgentToolRegistry.defaultTools(workspaceIndexer: indexer, store: nil)
        let contextFiles = indexer.loadProjectContextFiles()

        XCTAssertEqual(contextFiles.count, 1)
        XCTAssertEqual(contextFiles[0].path, "AGENTS.md")
        XCTAssertTrue(contextFiles[0].content.contains("RateLimiter.swift"))

        let prompt = PiSystemPrompt.build(
            tools: tools,
            appendSystemPrompt: "当前会议：限流评审",
            model: .init(id: "deepseek-chat", name: "deepseek-chat", provider: "deepseek"),
            cwd: root.path,
            contextFiles: contextFiles
        )

        XCTAssertTrue(prompt.hasPrefix(PiSystemPrompt.defaultPreamble))
        XCTAssertTrue(prompt.contains("<tools>\n- read: Read file contents"))
        XCTAssertTrue(prompt.contains("- grep: Search file contents for patterns (respects .gitignore)"))
        XCTAssertTrue(prompt.contains("- find: Find files by glob pattern"))
        XCTAssertTrue(prompt.contains("- ls: List directory contents"))
        #if os(macOS)
        XCTAssertTrue(prompt.contains("- git: Inspect git status, log, blame, diff, and commits (read-only)"))
        #endif
        XCTAssertTrue(prompt.contains("- search_meetings: Search recorded meeting transcripts, summaries, notes, and action items"))
        XCTAssertTrue(prompt.contains("- read_meeting: Read full transcript and summary of a recorded meeting"))
        XCTAssertTrue(prompt.contains("- manage_todos: List, add, complete, reopen, or delete todo items in Earpiece's Todo List"))
        XCTAssertTrue(prompt.contains("Additional tools may be available.\n</tools>"))
        XCTAssertTrue(prompt.contains("<rules>"))
        XCTAssertTrue(prompt.contains("- Be concise in your responses"))
        XCTAssertTrue(prompt.contains("- Show file paths clearly when working with files"))
        XCTAssertTrue(prompt.contains("<addendum>\n当前会议：限流评审\n</addendum>"))
        XCTAssertTrue(prompt.contains("<project_context>\nProject-specific instructions and guidelines:"))
        XCTAssertTrue(prompt.contains("<project_instructions path=\"AGENTS.md\">"))
        XCTAssertTrue(prompt.contains("<model>\nYou are powered by the model deepseek-chat (provider: deepseek).\n</model>"))
        XCTAssertTrue(prompt.contains("<cwd>\n\(root.path)\n</cwd>"))

        // Verify exact section order matches pi's system-prompt.ts
        let order = ["<tools>", "<rules>", "<addendum>", "<project_context>", "<model>", "<cwd>"]
        var lastOffset = prompt.startIndex
        for marker in order {
            let range = try XCTUnwrap(prompt.range(of: marker), "Missing section \(marker)")
            XCTAssertGreaterThanOrEqual(range.lowerBound, lastOffset, "Section \(marker) out of order")
            lastOffset = range.upperBound
        }
    }

    // 2. Unbounded >4-step chain (6 consecutive tool turns + final answer = 7 LLM turns)
    func testUnboundedSixStepToolChain() async throws {
        let root = try makeTempWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, day, startMS) = try makeTempStore(at: root)
        let indexer = WorkspaceIndexer()
        _ = indexer.index(profile: .init(name: "Limiter", folderPaths: [root.path]))

        let transport = ScriptedAgentTransport([
            // Turn 1: ls
            .init(events: [
                .toolCallDelta(index: 0, id: "call_1", name: "ls", argumentsDelta: #"{}"#),
                .finish(reason: "tool_calls"),
            ]),
            // Turn 2: find
            .init(events: [
                .toolCallDelta(index: 0, id: "call_2", name: "find", argumentsDelta: #"{"pattern":"*.swift"}"#),
                .finish(reason: "tool_calls"),
            ]),
            // Turn 3: grep
            .init(events: [
                .toolCallDelta(index: 0, id: "call_3", name: "grep", argumentsDelta: #"{"pattern":"maxRetries"}"#),
                .finish(reason: "tool_calls"),
            ]),
            // Turn 4: read
            .init(events: [
                .toolCallDelta(index: 0, id: "call_4", name: "read", argumentsDelta: #"{"path":"Sources/RateLimiter.swift","offset":1,"limit":50}"#),
                .finish(reason: "tool_calls"),
            ]),
            // Turn 5: search_meetings (> 4 steps!)
            .init(events: [
                .toolCallDelta(index: 0, id: "call_5", name: "search_meetings", argumentsDelta: #"{"query":"RateLimiter"}"#),
                .finish(reason: "tool_calls"),
            ]),
            // Turn 6: read_meeting (> 5 steps!)
            .init(events: [
                .toolCallDelta(index: 0, id: "call_6", name: "read_meeting", argumentsDelta: #"{"day":"\#(day)","conversation_start_ms":\#(startMS)}"#),
                .finish(reason: "tool_calls"),
            ]),
            // Turn 7: final answer
            .init(events: [
                .textDelta("已核实："),
                .textDelta("代码中 maxRetries = 5、backoffMS = 250，与限流压测评审一致。"),
                .finish(reason: "stop"),
            ]),
        ])

        let engine = MeetingCopilotEngine(workspaceIndexer: indexer, store: store, streamingTransport: transport)
        await engine.configure(brief: indexer.currentBrief(), userRoleBrief: "后端", peerLanguageMode: .chinese,
                               settings: settings, apiKey: nil)
        await engine.sendChatMessage("核实一下代码里的限流重试次数和上次评审是否一致")

        let messages = await engine.currentChatMessages()
        let reply = try XCTUnwrap(messages.last)
        XCTAssertFalse(reply.isStreaming)
        XCTAssertEqual(reply.text, "已核实：代码中 maxRetries = 5、backoffMS = 250，与限流压测评审一致。")
        XCTAssertEqual(reply.toolSteps.count, 6)
        XCTAssertEqual(reply.toolSteps.map(\.toolName), ["ls", "find", "grep", "read", "search_meetings", "read_meeting"])
        XCTAssertTrue(reply.toolSteps.allSatisfy { $0.status == .succeeded })
        XCTAssertTrue(reply.citations.contains { $0.contains("Sources/RateLimiter.swift") })
        XCTAssertTrue(reply.citations.contains { $0.contains("限流压测评审") })

        // Verify the 7th request actually received all 6 real tool outputs in its transcript
        let requests = await transport.capturedRequests
        XCTAssertEqual(requests.count, 7)
        let finalBody = String(decoding: try XCTUnwrap(requests.last?.httpBody), as: UTF8.self)
        XCTAssertTrue(finalBody.contains("Sources/RateLimiter.swift"))
        XCTAssertTrue(finalBody.contains("backoffMS = 250"))
        XCTAssertTrue(finalBody.contains("上次压测确认 RateLimiter 重试次数改为 5 次"))
    }

    // 3. Chunked SSE delta.tool_calls decoding + finish_reason == "length" truncation safeguard
    func testChunkedSSEToolCallsAndLengthTruncationSafeguard() async throws {
        var decoder = AgentStreamLineDecoder()
        let e1 = try decoder.ingest(#"data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_abc","type":"function","function":{"name":"re","arguments":"{\"pa"}}]}}]}"#)
        let e2 = try decoder.ingest(#"data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"name":"ad","arguments":"th\":\"a.swift\"}"}}]}}]}"#)
        let e3 = try decoder.ingest(#"data: {"choices":[{"delta":{},"finish_reason":"tool_calls"}]}"#)
        let e4 = try decoder.ingest("data: [DONE]")
        XCTAssertEqual(e1, [.toolCallDelta(index: 0, id: "call_abc", name: "re", argumentsDelta: #"{"pa"#)])
        XCTAssertEqual(e2, [.toolCallDelta(index: 0, id: nil, name: "ad", argumentsDelta: #"th":"a.swift"}"#)])
        XCTAssertEqual(e3, [.finish(reason: "tool_calls")])
        XCTAssertEqual(e4, [])
        XCTAssertTrue(decoder.done)

        // Now verify PiAgentLoop does NOT execute a tool call when finish_reason == "length"
        actor SpyTool: PiAgentTool {
            nonisolated let name = "spy"
            nonisolated let promptSnippet = "Spy tool"
            nonisolated let promptGuidelines: [String] = []
            nonisolated var definition: LLMToolDefinition {
                LLMToolDefinition(name: "spy", description: "spy", parameters: ["type": .string("object")])
            }
            var invocations = 0
            func execute(arguments: [String: JSONValue]) async -> PiToolExecutionResult {
                invocations += 1
                return PiToolExecutionResult(content: "ran", summary: "ok")
            }
        }
        let spy = SpyTool()
        let transport = ScriptedAgentTransport([
            .init(events: [
                .toolCallDelta(index: 0, id: "call_trunc", name: "spy", argumentsDelta: #"{"path":"cut"#),
                .finish(reason: "length"),
            ]),
            .init(events: [
                .textDelta("已收到截断提示并恢复回答。"),
                .finish(reason: "stop"),
            ]),
        ])

        let result = try await PiAgentLoop.run(
            systemPrompt: "sys",
            userMessage: "hi",
            tools: [spy],
            settings: settings,
            apiKey: nil,
            streamingTransport: transport
        )
        let spyCount = await spy.invocations
        XCTAssertEqual(spyCount, 0, "Truncated tool call on finish_reason=length must NOT be executed")
        XCTAssertEqual(result.turnCount, 2)
        XCTAssertEqual(result.finalText, "已收到截断提示并恢复回答。")
        XCTAssertEqual(result.toolSteps.first?.status, .error)
    }

    // 4. Error resilience & security sandboxing (unknown tool, bad JSON, path traversal, .env, unsafe git)
    func testSandboxSecurityAndErrorRecovery() async throws {
        let root = try makeTempWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }
        let indexer = WorkspaceIndexer()
        _ = indexer.index(profile: .init(name: "Sec", folderPaths: [root.path]))
        let tools = PiAgentToolRegistry.defaultTools(workspaceIndexer: indexer, store: nil)

        let transport = ScriptedAgentTransport([
            .init(events: [
                .toolCallDelta(index: 0, id: "c1", name: "nonexistent_tool", argumentsDelta: #"{}"#),
                .toolCallDelta(index: 1, id: "c2", name: "read", argumentsDelta: #"{not-json"#),
                .toolCallDelta(index: 2, id: "c3", name: "read", argumentsDelta: #"{"path":"../etc/passwd"}"#),
                .toolCallDelta(index: 3, id: "c4", name: "read", argumentsDelta: #"{"path":".env"}"#),
                .toolCallDelta(index: 4, id: "c5", name: "git", argumentsDelta: #"{"subcommand":"push"}"#),
                .toolCallDelta(index: 5, id: "c6", name: "git", argumentsDelta: #"{"subcommand":"diff","args":["--output=/tmp/pwn"]}"#),
                .finish(reason: "tool_calls"),
            ]),
            .init(events: [
                .textDelta("所有非法操作均已被拦截，我改用安全方式回复。"),
                .finish(reason: "stop"),
            ]),
        ])

        let result = try await PiAgentLoop.run(
            systemPrompt: "sys",
            userMessage: "test security",
            tools: tools,
            settings: settings,
            apiKey: nil,
            streamingTransport: transport
        )

        XCTAssertEqual(result.turnCount, 2)
        XCTAssertEqual(result.toolSteps.count, 6)
        XCTAssertTrue(result.toolSteps.allSatisfy { $0.status == .error })
        XCTAssertEqual(result.finalText, "所有非法操作均已被拦截，我改用安全方式回复。")

        // Verify .env secret never leaked into messages
        let requests = await transport.capturedRequests
        let secondReqBody = String(decoding: try XCTUnwrap(requests.last?.httpBody), as: UTF8.self)
        XCTAssertFalse(secondReqBody.contains("do_not_expose"))
        XCTAssertTrue(secondReqBody.contains("Unknown tool"))
        XCTAssertTrue(secondReqBody.contains("Invalid JSON"))
        XCTAssertTrue(secondReqBody.contains("Disallowed git subcommand"))
        XCTAssertTrue(secondReqBody.contains("Blocked git flag"))

        // Verify resolveCitation strictly rejects untrusted files
        XCTAssertNotNil(indexer.resolveCitation("Sources/RateLimiter.swift:4-5"))
        XCTAssertNil(indexer.resolveCitation("untrusted.md:2-3"))
        XCTAssertNil(indexer.resolveCitation(".env:1"))
    }

    // 5. Real read-only git inspection on a temp git repo + stopChat() cancellation
    #if os(macOS)
    func testRealReadOnlyGitToolAndStopChat() async throws {
        let root = try makeTempWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }

        func git(_ args: [String]) throws {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            proc.arguments = args
            proc.currentDirectoryURL = root
            try proc.run()
            proc.waitUntilExit()
            XCTAssertEqual(proc.terminationStatus, 0, "git \(args.joined(separator: " ")) failed")
        }
        try git(["init", "-q"])
        try git(["config", "user.email", "test@earpiece.local"])
        try git(["config", "user.name", "Earpiece Test"])
        try git(["add", "-f", "Sources/RateLimiter.swift", "AGENTS.md"])
        try git(["commit", "-q", "-m", "Add RateLimiter backoff config"])

        let indexer = WorkspaceIndexer()
        _ = indexer.index(profile: .init(name: "Repo", folderPaths: [root.path]))
        let gitTool = PiGitTool(indexer: indexer)

        let logResult = await gitTool.execute(arguments: [
            "subcommand": .string("log"),
            "args": .array([.string("--oneline"), .string("-n"), .string("5")]),
        ])
        XCTAssertFalse(logResult.isError)
        XCTAssertTrue(logResult.content.contains("Add RateLimiter backoff config"))

        let blameResult = await gitTool.execute(arguments: [
            "subcommand": .string("blame"),
            "args": .array([.string("Sources/RateLimiter.swift")]),
        ])
        XCTAssertFalse(blameResult.isError)
        XCTAssertTrue(blameResult.content.contains("Earpiece Test"))
        XCTAssertTrue(blameResult.content.contains("maxRetries = 5"))

        // Verify stopChat() cleanly aborts an in-flight streaming agent turn
        let hanging = ScriptedAgentTransport([
            .init(events: [.textDelta("正在查证")], holdUntilCancelled: true),
        ])
        let engine = MeetingCopilotEngine(workspaceIndexer: indexer, store: nil, streamingTransport: hanging)
        await engine.configure(brief: indexer.currentBrief(), userRoleBrief: "", peerLanguageMode: .chinese,
                               settings: settings, apiKey: nil)
        let sendTask = Task { await engine.sendChatMessage("请帮我深度排查") }
        for _ in 0..<200 {
            if await engine.currentChatMessages().last?.text == "正在查证" { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        await engine.stopChat()
        await sendTask.value
        let afterStop = await engine.currentChatMessages()
        XCTAssertEqual(afterStop.last?.text, "正在查证")
        XCTAssertEqual(afterStop.last?.isStreaming, false)
    }
    #endif

    // 6. manage_todos tool: batch add with meeting attribution, deduplication, list, complete, reopen, delete & live callback
    func testManageTodosToolFullLifecycle() async throws {
        let root = try makeTempWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, day, startMS) = try makeTempStore(at: root)

        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var n = 0
            var value: Int { lock.withLock { n } }
            func inc() { lock.withLock { n += 1 } }
        }
        let mutations = Counter()
        let tool = PiManageTodosTool(store: store, onTodosMutated: { mutations.inc() })

        // Batch add 2 todos attributed to the recorded meeting
        let addRes = await tool.execute(arguments: [
            "action": .string("add"),
            "day": .string(day),
            "conversation_start_ms": .int(startMS),
            "items": .array([
                .object(["task": .string("在群里确认发版一级模块归属"), "owner": .string("我")]),
                .object(["task": .string("按模板补充测试报告")]),
            ]),
        ])
        XCTAssertFalse(addRes.isError)
        XCTAssertTrue(addRes.content.contains("Added 2 todo(s)"))
        XCTAssertTrue(addRes.content.contains("限流压测评审"))
        XCTAssertEqual(mutations.value, 1)

        let stored = try store.manualTodos()
        XCTAssertEqual(stored.count, 2)
        XCTAssertEqual(stored[0].sourceTitle, "限流压测评审")
        XCTAssertEqual(stored[0].conversationStartMS, startMS)
        XCTAssertEqual(stored[0].owner, "我")

        // Duplicate add should be skipped cleanly without mutating
        let dupRes = await tool.execute(arguments: [
            "action": .string("add"),
            "task": .string("按模板补充测试报告"),
        ])
        XCTAssertFalse(dupRes.isError)
        XCTAssertTrue(dupRes.content.contains("Skipped 1"))
        XCTAssertEqual(try store.manualTodos().count, 2)
        XCTAssertEqual(mutations.value, 1)

        // List open todos
        let listRes = await tool.execute(arguments: ["action": .string("list")])
        XCTAssertFalse(listRes.isError)
        XCTAssertTrue(listRes.content.contains("在群里确认发版一级模块归属"))
        XCTAssertTrue(listRes.content.contains("manual:\(stored[0].id)"))

        // Complete first todo
        let completeRes = await tool.execute(arguments: [
            "action": .string("complete"),
            "ids": .array([.string("manual:\(stored[0].id)")]),
        ])
        XCTAssertFalse(completeRes.isError)
        XCTAssertEqual(mutations.value, 2)
        XCTAssertTrue(try store.manualTodos().first(where: { $0.id == stored[0].id })?.isDone == true)

        // Reopen first todo
        let reopenRes = await tool.execute(arguments: [
            "action": .string("reopen"),
            "id": .string("manual:\(stored[0].id)"),
        ])
        XCTAssertFalse(reopenRes.isError)
        XCTAssertEqual(mutations.value, 3)
        XCTAssertTrue(try store.manualTodos().first(where: { $0.id == stored[0].id })?.isDone == false)

        // Delete second todo
        let deleteRes = await tool.execute(arguments: [
            "action": .string("delete"),
            "ids": .array([.string("manual:\(stored[1].id)")]),
        ])
        XCTAssertFalse(deleteRes.isError)
        XCTAssertEqual(mutations.value, 4)
        XCTAssertEqual(try store.manualTodos().count, 1)
    }
}
