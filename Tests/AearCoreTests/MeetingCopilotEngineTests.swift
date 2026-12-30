import Foundation
import XCTest
@testable import AearCore

final class MeetingCopilotEngineTests: XCTestCase {
    private let settings = LLMSettings(enabled: true, preset: .ollama, copilotModel: " fast ")

    private actor Mock: LLMStreamingTransport, LLMHTTPTransport {
        var requests: [URLRequest] = []
        var summaries: [URLRequest] = []
        var cancelled = false
        let answer: String
        let holdFirst: Bool

        init(_ answer: String = "[FOCUS]新问题[EVIDENCE]已核对", holdFirst: Bool = false) {
            self.answer = answer
            self.holdFirst = holdFirst
        }

        func stream(_ request: URLRequest) async throws -> AsyncThrowingStream<String, Error> {
            requests.append(request)
            let hold = holdFirst && requests.count == 1
            return AsyncThrowingStream { continuation in
                if hold {
                    continuation.onTermination = { termination in
                        if case .cancelled = termination { Task { await self.markCancelled() } }
                    }
                    continuation.yield("[FOCUS]旧问题")
                } else {
                    for char in answer { continuation.yield(String(char)) }
                    continuation.finish()
                }
            }
        }

        private func markCancelled() { cancelled = true }

        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            summaries.append(request)
            let body = ["choices": [["message": ["content": String(repeating: "摘", count: 500)]]]]
            return (try JSONSerialization.data(withJSONObject: body),
                    HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
    }

    private func eventually(_ condition: () async -> Bool) async throws {
        for _ in 0..<200 {
            if await condition() { return }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("未在期限内观察到预期状态")
    }

    private func makeEngine(_ mock: Mock) async -> MeetingCopilotEngine {
        let engine = MeetingCopilotEngine(workspaceIndexer: WorkspaceIndexer(), store: nil,
                                         streamingTransport: mock, httpTransport: mock)
        await engine.configure(brief: nil, userRoleBrief: "研发", peerLanguageMode: .english,
                               settings: settings, apiKey: nil)
        return engine
    }

    private actor DelayedToolCall: LLMStreamingTransport {
        private var continuation: AsyncThrowingStream<LLMStreamEvent, Error>.Continuation?
        private(set) var count = 0

        func stream(_ request: URLRequest) async throws -> AsyncThrowingStream<String, Error> {
            throw URLError(.unsupportedURL)
        }

        func streamEvents(_ request: URLRequest) async throws -> AsyncThrowingStream<LLMStreamEvent, Error> {
            count += 1
            let pair = AsyncThrowingStream<LLMStreamEvent, Error>.makeStream()
            if count == 1 {
                continuation = pair.continuation
            } else {
                pair.continuation.yield(.textDelta("done"))
                pair.continuation.finish()
            }
            return pair.stream
        }

        func release() {
            continuation?.yield(.toolCallDelta(index: 0, id: "late", name: "manage_todos",
                argumentsDelta: #"{"action":"add","task":"late write"}"#))
            continuation?.yield(.finish(reason: "tool_calls"))
            continuation?.finish()
        }
    }

    func testLateToolCallAfterDisableKeyChangeOrCallerCancellation() async throws {
        enum Change: CaseIterable { case disable, key, cancel }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try Store(url: root.appendingPathComponent("test.sqlite3"))
        for change in Change.allCases {
            let transport = DelayedToolCall()
            let engine = MeetingCopilotEngine(workspaceIndexer: WorkspaceIndexer(), store: store, streamingTransport: transport)
            await engine.configure(brief: nil, userRoleBrief: "", peerLanguageMode: .chinese, settings: settings, apiKey: nil)
            let send = Task { await engine.sendChatMessage("add a todo") }
            try await eventually { await transport.count == 1 }
            switch change {
            case .disable, .key:
                var updated = settings
                updated.enabled = change != .disable
                await engine.configure(brief: nil, userRoleBrief: "", peerLanguageMode: .chinese,
                                       settings: updated, apiKey: change == .key ? "new" : nil)
            case .cancel:
                send.cancel()
            }
            await transport.release()
            await send.value
            let count = await transport.count
            let messages = await engine.currentChatMessages()
            XCTAssertEqual(count, 1, "\(change)")
            XCTAssertEqual(messages.last?.isStreaming, false)
            XCTAssertTrue(try store.manualTodos().isEmpty, "\(change)")
        }
    }

    func testMissingOrMismatchedBriefNeverReadsPreviousWorkspace() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try "func invoiceLookup() { return 7134991 }".write(to: root.appendingPathComponent("A.swift"),
                                                             atomically: true, encoding: .utf8)
        try "A-only instructions".write(to: root.appendingPathComponent("AGENTS.md"), atomically: true, encoding: .utf8)
        let index = WorkspaceIndexer()
        let a = index.index(profile: .init(name: "A", folderPaths: [root.path]))
        let b = WorkspaceIndexer().index(profile: .init(name: "B", folderPaths: []))
        let engine = MeetingCopilotEngine(workspaceIndexer: index, store: nil, streamingTransport: Mock())
        await engine.configure(brief: a, userRoleBrief: "", peerLanguageMode: .chinese, settings: settings, apiKey: nil)
        await engine.sendChatMessage("invoiceLookup")
        let initial = await engine.lastBuiltChatSystemPrompt()
        XCTAssertTrue(initial.contains("A-only instructions"))
        for brief in [nil, b] {
            await engine.configure(brief: brief, userRoleBrief: "", peerLanguageMode: .chinese, settings: settings, apiKey: nil)
            let (updates, sink) = AsyncStream<CopilotInsightSnapshot>.makeStream()
            await engine.setOnSnapshotUpdate { sink.yield($0) }
            let history = await engine.currentChatMessages()
            XCTAssertTrue(history.isEmpty)
            await engine.ingestTurn(.init(startMS: DayTime.nowMS(), role: .peer, text: "invoiceLookup？"))
            let auto = await engine.lastBuiltPrompts()
            XCTAssertFalse(try XCTUnwrap(auto?.user).contains("7134991"))
            await engine.manualLookupOrAsk("invoiceLookup")
            let manual = await engine.lastBuiltPrompts()
            XCTAssertFalse(try XCTUnwrap(manual?.user).contains("7134991"))
            await engine.setOnSnapshotUpdate(nil)
            sink.finish()
            for await update in updates {
                XCTAssertTrue(update.activeSearchStatus.isEmpty, "No files or meeting store to query")
            }
            await engine.sendChatMessage("invoiceLookup")
            let prompt = await engine.lastBuiltChatSystemPrompt()
            XCTAssertFalse(prompt.contains("A-only instructions"))
            XCTAssertFalse(prompt.contains(root.path))
        }
    }

    private func requestPrompts(_ request: URLRequest) throws -> (system: String, user: String) {
        let body = try JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any]
        let messages = try XCTUnwrap(body?["messages"] as? [[String: Any]])
        let system = try XCTUnwrap(messages.first { ($0["role"] as? String) == "system" }?["content"] as? String)
        let user = try XCTUnwrap(messages.last { ($0["role"] as? String) == "user" }?["content"] as? String)
        return (system, user)
    }

    func testSettingsAndStreamingRequest() async throws {
        var legacy = try JSONDecoder().decode(LLMSettings.self, from: Data(#"{"model":" normal "}"#.utf8))
        XCTAssertEqual(legacy.copilotModel, "")
        legacy.copilotModel = "  "
        XCTAssertEqual(legacy.effectiveCopilotModel, "normal")
        XCTAssertEqual(try JSONDecoder().decode(LLMSettings.self, from: JSONEncoder().encode(settings)), settings)
        let mock = Mock("one two")
        let result = try await LLMClient.streamComplete(settings: settings, apiKey: nil,
            modelOverride: " override ", systemPrompt: "system", userPrompt: "user", streamingTransport: mock)
        XCTAssertEqual(result, "one two")
        let requests = await mock.requests
        let data = try XCTUnwrap(requests.first?.httpBody)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(body["stream"] as? Bool, true)
        XCTAssertEqual(body["model"] as? String, "override")
        do {
            _ = try await LLMClient.streamComplete(settings: LLMSettings(enabled: true), apiKey: nil,
                systemPrompt: "", userPrompt: "", streamingTransport: mock)
            XCTFail("缺少密钥时不应发请求")
        } catch { XCTAssertEqual(error as? LLMError, .missingAPIKey) }
    }

    func testSSEAndPlainJSON() throws {
        var decoder = CompletionLineDecoder()
        XCTAssertNil(try decoder.ingest(": heartbeat"))
        XCTAssertNil(try decoder.ingest(#"data: {"choices":[{"delta":{"role":"assistant"}}]}"#))
        XCTAssertEqual(try decoder.ingest(#"data: {"choices":[{"delta":{"content":" 好"}}]}"#), " 好")
        XCTAssertNil(try decoder.ingest("data: [DONE]"))
        XCTAssertTrue(decoder.done)
        XCTAssertNil(try decoder.ingest("data: invalid"))
        var plain = CompletionLineDecoder()
        XCTAssertNil(try plain.ingest("{"))
        XCTAssertNil(try plain.ingest(#""choices":[{"message":{"content":"整包"}}]}"#))
        XCTAssertEqual(try plain.finish(), "整包")
        var broken = CompletionLineDecoder()
        XCTAssertThrowsError(try broken.ingest("data: invalid"))
    }

    func testCharacterByCharacter() {
        var parser = CopilotStreamParser(baseEvidenceQuery: "查询", baseCitations: ["a.swift:2"])
        let text = "[FOCUS]预算[SUBTEXT]意图[EVIDENCE]⚠️核对[1][REPLY_A]确认 | Yes || 好[REPLY_B]暂缓 | Wait || 稍等[CUE]现在"
        var ids = Set<String>()
        for character in text {
            let partial = parser.ingest(String(character))
            XCTAssertTrue(partial.isStreaming)
            if let card = partial.evidence { ids.insert(card.id) }
            XCTAssertFalse(partial.focus.contains("["))
        }
        let snapshot = parser.finish(triggerReason: "test")
        XCTAssertEqual(ids.count, 1)
        XCTAssertFalse(snapshot.isStreaming)
        XCTAssertEqual(snapshot.lastTriggerReason, "test")
        XCTAssertEqual(snapshot.focus, "预算")
        XCTAssertEqual(snapshot.subtext, "意图")
        XCTAssertEqual(snapshot.evidence?.conclusion, "⚠️核对[1]")
        XCTAssertEqual(snapshot.evidence?.query, "查询")
        XCTAssertEqual(snapshot.evidence?.citations, ["a.swift:2"])
        XCTAssertEqual(snapshot.evidence?.isFactMismatchWarning, true)
        XCTAssertEqual(snapshot.replies, [.init(stance: "确认", primaryText: "Yes", chineseHint: "好"),
                                          .init(stance: "暂缓", primaryText: "Wait", chineseHint: "稍等")])
        XCTAssertEqual(snapshot.interjectionCue, "现在")
        var another = CopilotStreamParser()
        XCTAssertEqual(another.ingest("[EVIDENCE]事实出入").evidence?.isFactMismatchWarning, true)
    }

    func testConstantWindowAndCompression() async throws {
        let mock = Mock()
        let engine = await makeEngine(mock)
        var prefix: Data?
        for index in 1...69 {
            await engine.ingestTurn(.init(startMS: Int64(index), role: .me,
                                          text: String(repeating: "长", count: 800) + "轮次\(index)号"))
            if index.isMultiple(of: 10) || index == 69 {
                await engine.triggerManualAssist()
                let prompts = await engine.lastBuiltPrompts()
                let prompt = try XCTUnwrap(prompts)
                if prefix == nil { prefix = Data(prompt.system.utf8) }
                XCTAssertEqual(Data(prompt.system.utf8), prefix)
                XCTAssertLessThan(prompt.user.count, 4000)
                XCTAssertEqual(prompt.user.components(separatedBy: "[me]").count - 1, min(index, 12))
                XCTAssertTrue(prompt.user.contains("轮次\(index)号"))
                if index > 12 { XCTAssertFalse(prompt.user.contains("轮次\(index - 12)号")) }
            }
        }
        try await eventually { await mock.summaries.count == 6 }
        let digest = await engine.currentRollingDigest()
        XCTAssertEqual(digest.count, 420)
        let calls = await mock.summaries
        let first = try XCTUnwrap(calls.first?.httpBody)
        XCTAssertEqual(String(decoding: first, as: UTF8.self).components(separatedBy: "[me]").count - 1, 10)
        await engine.resetSession()
        let empty = await engine.currentRollingDigest()
        XCTAssertTrue(empty.isEmpty)
    }

    func testLiveGrepThenReadStreamsStatusAndMergesCitations() async throws {
        actor Transport: LLMStreamingTransport {
            var requests: [URLRequest] = []

            func stream(_ request: URLRequest) async throws -> AsyncThrowingStream<String, Error> {
                throw URLError(.unsupportedURL)
            }

            func streamEvents(_ request: URLRequest) async throws -> AsyncThrowingStream<LLMStreamEvent, Error> {
                requests.append(request)
                let round = requests.count
                return AsyncThrowingStream { sink in
                    switch round {
                    case 1:
                        sink.yield(.toolCallDelta(index: 0, id: "g", name: "grep",
                                                  argumentsDelta: #"{"pattern":"graceSeconds"}"#))
                        sink.yield(.finish(reason: "tool_calls"))
                    case 2:
                        sink.yield(.toolCallDelta(index: 0, id: "r", name: "read",
                                                  argumentsDelta: #"{"path":"Policy.swift"}"#))
                        sink.yield(.finish(reason: "tool_calls"))
                    default:
                        sink.yield(.textDelta("[FOCUS]超时"))
                        sink.yield(.textDelta("[EVIDENCE]宽限 15 秒[REPLY_A]确认 | 15 秒[CUE]现在"))
                        sink.yield(.finish(reason: "stop"))
                    }
                    sink.finish()
                }
            }
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let index = WorkspaceIndexer()
        let brief = index.index(profile: .init(name: "Policy", folderPaths: [root.path]))
        try "let graceSeconds = 15".write(to: root.appendingPathComponent("Policy.swift"), atomically: true, encoding: .utf8)
        let transport = Transport()
        let engine = MeetingCopilotEngine(workspaceIndexer: index, store: nil, streamingTransport: transport)
        await engine.configure(brief: brief, userRoleBrief: "", peerLanguageMode: .chinese, settings: settings, apiKey: nil)
        let (updates, sink) = AsyncStream<CopilotInsightSnapshot>.makeStream()
        await engine.setOnSnapshotUpdate { sink.yield($0) }
        await engine.manualLookupOrAsk("宽限多久？")
        sink.finish()
        var events = [CopilotInsightSnapshot]()
        for await value in updates { events.append(value) }
        XCTAssertTrue(events.contains { $0.isStreaming && $0.activeSearchStatus.contains("grep") && $0.activeSearchStatus.contains("graceSeconds") })
        XCTAssertTrue(events.contains { $0.activeSearchStatus.contains("read Policy.swift") })
        XCTAssertTrue(events.contains { $0.isStreaming && $0.focus == "超时" && $0.evidence == nil })
        let final = try XCTUnwrap(events.last)
        XCTAssertFalse(final.isStreaming)
        XCTAssertEqual(final.activeSearchStatus, "")
        XCTAssertEqual(final.evidence?.citations, ["Policy.swift:1", "Policy.swift:1-1"])
        XCTAssertEqual(final.interjectionCue, "现在")
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 3)
        let bodies = try requests.map { try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap($0.httpBody)) as? [String: Any]) }
        XCTAssertEqual((bodies.first?["tools"] as? [Any])?.count, 2)
        XCTAssertNil(bodies.last?["tools"])
        let messages = try XCTUnwrap(bodies.last?["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.compactMap { $0["tool_call_id"] as? String }, ["g", "r"])
        XCTAssertTrue((messages.last?["content"] as? String)?.contains("graceSeconds = 15") == true)
    }

    func testLocalEvidence() async throws {
        let root = URL(fileURLWithPath: "/tmp/earpiece-copilot-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try "func invoiceLookup() { return 4321 }".write(to: root.appendingPathComponent("Billing.swift"),
                                                          atomically: true, encoding: .utf8)
        let store = try Store(url: root.appendingPathComponent("test.sqlite3"))
        let start = DayTime.nowMS() - 86_400_000
        try store.upsertConversationSummary(.init(day: DayTime.dayKey(forMS: start), conversationStartMS: start,
            conversationEndMS: start + 5000, title: "invoiceLookup 历史评审", summary: "invoiceLookup 约定",
            keyPoints: [], actionItems: [], model: "mock"))
        let index = WorkspaceIndexer()
        let brief = index.index(profile: .init(name: "Billing", folderPaths: [root.path]))
        XCTAssertEqual(brief.indexedFileCount, 1)
        XCTAssertFalse(index.search(query: "invoiceLookup").isEmpty)
        let mock = Mock()
        let engine = MeetingCopilotEngine(workspaceIndexer: index, store: store,
                                         streamingTransport: mock, httpTransport: mock)
        await engine.configure(brief: brief, userRoleBrief: "财务", peerLanguageMode: .chinese,
                               settings: settings, apiKey: nil)
        for manual in [false, true] {
            let (stream, sink) = AsyncStream<CopilotInsightSnapshot>.makeStream()
            await engine.setOnSnapshotUpdate { sink.yield($0) }
            if manual { await engine.manualLookupOrAsk("invoiceLookup") }
            else { await engine.ingestTurn(.init(startMS: DayTime.nowMS(), role: .peer, text: "invoiceLookup？")) }
            await engine.setOnSnapshotUpdate(nil)
            sink.finish()
            var updates = [CopilotInsightSnapshot]()
            for await event in stream { updates.append(event) }
            XCTAssertEqual(updates.first?.activeSearchStatus, "正在查询本地资料…")
            XCTAssertTrue(updates.first?.isStreaming == true)
            XCTAssertTrue(updates.dropFirst().first?.activeSearchStatus.isEmpty == true)
            XCTAssertTrue(updates.last?.activeSearchStatus.isEmpty == true)
            let prompts = await engine.lastBuiltPrompts()
            let user = try XCTUnwrap(prompts?.user)
            XCTAssertTrue(user.contains("<retrieved_evidence>"))
            XCTAssertTrue(user.contains("4321"))
            XCTAssertTrue(user.contains("历史评审"))
            let snapshot = await engine.currentSnapshot()
            XCTAssertGreaterThanOrEqual(snapshot.evidence?.citations.count ?? 0, 2)
        }

        let directRequests = await mock.requests
        XCTAssertEqual(directRequests.count, 2)
        let question = "刚才那个人说的啥意思"
        XCTAssertTrue(index.search(query: question).isEmpty)
        await engine.resetSession()
        await engine.ingestTurn(.init(startMS: 1, role: .peer, text: "旧话题"))
        await engine.ingestTurn(.init(startMS: 2, role: .mixed, text: "订单处理"))
        await engine.ingestTurn(.init(startMS: 3, role: .peer, text: "Use invoiceLookup.", translatedText: "查询发票"))
        await engine.ingestTurn(.init(startMS: 4, role: .me, text: "我的发言"))
        await engine.ingestTurn(.init(startMS: 5, role: .peer, text: "还未定稿", isFinal: false))
        await engine.sendChatMessage(question)
        let messages = await engine.currentChatMessages()
        let reply = try XCTUnwrap(messages.last)
        XCTAssertEqual(reply.retrievalQuery, question)
        let requests = await mock.requests
        let lastReq = try XCTUnwrap(requests.last)
        let prompts = try requestPrompts(lastReq)
        XCTAssertTrue(prompts.system.contains(PiSystemPrompt.defaultPreamble))
        XCTAssertTrue(prompts.system.contains("<tools>"))
        XCTAssertTrue(prompts.system.contains("财务"))
        XCTAssertTrue(prompts.system.contains(brief.promptContext.prefix(2400)))
        XCTAssertTrue(prompts.system.contains("Use invoiceLookup."))
        XCTAssertEqual(prompts.user, question)
        let reqBody = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(lastReq.httpBody)) as? [String: Any])
        let declaredTools = try XCTUnwrap(reqBody["tools"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(declaredTools.count, 6)
    }

    func testChatWindowAndIndependentSystemPrompt() async throws {
        let mock = Mock("直接回答")
        let engine = await makeEngine(mock)
        await engine.updateMeetingContext(title: "交付计划", participants: ["张三"])
        for i in 1...21 {
            await engine.ingestTurn(.init(startMS: Int64(i), role: .me, text: "轮次\(i)号"))
        }
        try await eventually { !(await engine.currentRollingDigest()).isEmpty }
        await engine.triggerManualAssist()
        let before = await engine.lastBuiltPrompts()
        let original = try XCTUnwrap(before)
        for i in 1...6 { await engine.sendChatMessage("  追问\(i)号\n") }
        let requests = await mock.requests
        let lastReq = try XCTUnwrap(requests.last)
        let prompts = try requestPrompts(lastReq)
        XCTAssertFalse(prompts.system.contains("[FOCUS]"))
        XCTAssertFalse(prompts.system.contains("[REPLY_A]"))
        XCTAssertTrue(prompts.system.contains(PiSystemPrompt.defaultPreamble))
        XCTAssertTrue(prompts.system.contains("研发"))
        XCTAssertTrue(prompts.system.contains("当前会议：交付计划 | 参会人：张三"))
        XCTAssertTrue(prompts.system.contains("早期会议摘要：摘"))
        XCTAssertEqual(prompts.system.components(separatedBy: "[me]").count - 1, 20)
        XCTAssertFalse(prompts.system.contains("轮次1号"))
        XCTAssertTrue(prompts.system.contains("轮次2号"))
        let reqBody = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(lastReq.httpBody)) as? [String: Any])
        let wireMessages = try XCTUnwrap(reqBody["messages"] as? [[String: Any]])
        // 1 system + 5 prior (user+assistant) turns + 1 latest user turn = 12 messages
        XCTAssertEqual(wireMessages.count, 12)
        XCTAssertEqual(prompts.user, "追问6号")
        let unchanged = await engine.lastBuiltPrompts()
        XCTAssertEqual(unchanged?.user, original.user)
        await engine.triggerManualAssist()
        let after = await engine.lastBuiltPrompts()
        XCTAssertEqual(Data(try XCTUnwrap(after).system.utf8), Data(original.system.utf8))
        XCTAssertEqual(original.user.components(separatedBy: "[me]").count - 1, 12)
    }

    func testChatDoesNotInterruptActiveAssist() async throws {
        let mock = Mock("继续讨论", holdFirst: true)
        let engine = await makeEngine(mock)
        let assist = Task { await engine.triggerManualAssist() }
        try await eventually { await engine.currentSnapshot().focus == "旧问题" }
        let before = await engine.currentSnapshot()
        let (updates, continuation) = AsyncStream<[CopilotChatMessage]>.makeStream()
        await engine.setOnChatUpdate { continuation.yield($0) }
        await engine.sendChatMessage(" 怎么接话 ")
        await engine.clearChat()
        continuation.finish()
        var events: [[CopilotChatMessage]] = []
        for await event in updates { events.append(event) }
        let first = try XCTUnwrap(events.first)
        XCTAssertEqual(first.map(\.role), [.user, .assistant])
        XCTAssertEqual(first.map(\.text), ["怎么接话", ""])
        XCTAssertTrue(first[1].isStreaming)
        XCTAssertTrue(events.contains { $0.last?.text == "继续" && $0.last?.isStreaming == true })
        let completed = try XCTUnwrap(events.dropLast().last?.last)
        XCTAssertEqual(completed.id, first[1].id)
        XCTAssertEqual(completed.text, "继续讨论")
        XCTAssertFalse(completed.isStreaming)
        XCTAssertEqual(events.last, [])
        let after = await engine.currentSnapshot()
        XCTAssertEqual(before, after)
        let cancelled = await mock.cancelled
        XCTAssertFalse(cancelled)
        await engine.resetSession()
        await assist.value
    }

    func testOnlyNewChatPreemptsOldChat() async throws {
        let mock = Mock(holdFirst: true)
        let engine = await makeEngine(mock)
        let first = Task { await engine.sendChatMessage("第一次") }
        try await eventually { await engine.currentChatMessages().last?.text == "[FOCUS]旧问题" }
        await engine.triggerManualAssist()
        await engine.sendChatMessage(" \n ")
        let pending = await engine.currentChatMessages()
        XCTAssertEqual(pending.last?.isStreaming, true)
        await engine.sendChatMessage("第二次")
        await first.value
        try await eventually { await mock.cancelled }
        let final = await engine.currentChatMessages()
        XCTAssertEqual(final.map(\.role), [.user, .assistant, .user, .assistant])
        XCTAssertFalse(final.contains(where: \.isStreaming))
        XCTAssertEqual(final[1].text, "[FOCUS]旧问题")
        XCTAssertEqual(final.last?.text, "[FOCUS]新问题[EVIDENCE]已核对")
    }

    func testChatClearAndSessionResetCancelPendingUpdates() async throws {
        for reset in [false, true] {
            let mock = Mock(holdFirst: true)
            let engine = await makeEngine(mock)
            let task = Task { await engine.sendChatMessage("继续") }
            try await eventually { await engine.currentChatMessages().last?.text == "[FOCUS]旧问题" }
            let cleared = expectation(description: "清空回调")
            await engine.setOnChatUpdate { if $0.isEmpty { cleared.fulfill() } }
            if reset { await engine.resetSession() } else { await engine.clearChat() }
            await task.value
            await fulfillment(of: [cleared], timeout: 1)
            try await eventually { await mock.cancelled }
            let messages = await engine.currentChatMessages()
            XCTAssertTrue(messages.isEmpty)
        }
    }

    func testChatValidationAndStreamFailure() async throws {
        struct Failing: LLMStreamingTransport {
            func stream(_ request: URLRequest) async throws -> AsyncThrowingStream<String, Error> {
                AsyncThrowingStream {
                    $0.yield("未完成")
                    $0.finish(throwing: URLError(.networkConnectionLost))
                }
            }
        }
        let engine = MeetingCopilotEngine(workspaceIndexer: WorkspaceIndexer(), store: nil, streamingTransport: Failing())
        await engine.sendChatMessage("\n  ")
        await engine.sendChatMessage("  启动  ")
        let disabled = await engine.currentChatMessages()
        XCTAssertEqual(disabled.map(\.text), ["启动", "请先在设置中启用副驾并配置 AI 模型"])
        await engine.configure(brief: nil, userRoleBrief: "", peerLanguageMode: .chinese, settings: settings, apiKey: nil)
        await engine.sendChatMessage("重试")
        let failed = await engine.currentChatMessages()
        XCTAssertEqual(failed.last?.isStreaming, false)
        XCTAssertTrue(try XCTUnwrap(failed.last).text.contains("失败"))
        let ready = await makeEngine(Mock("收到"))
        await ready.sendChatMessage(String(repeating: "问", count: 801))
        let limited = await ready.currentChatMessages()
        XCTAssertEqual(limited.first?.text.count, 800)
        XCTAssertEqual(limited.last?.retrievalQuery.count, 800)
    }

    func testQuestionPreemptsStream() async throws {
        let mock = Mock(holdFirst: true)
        let engine = await makeEngine(mock)
        let first = Task { await engine.ingestTurn(.init(startMS: 1, role: .peer, text: "怎么做？")) }
        try await eventually { await engine.currentSnapshot().focus == "旧问题" }
        await engine.ingestTurn(.init(startMS: 2, role: .peer, text: "Why now?"))
        try await eventually { await mock.cancelled }
        await first.value
        let final = await engine.currentSnapshot()
        XCTAssertEqual(final.focus, "新问题")
        XCTAssertFalse(final.isStreaming)
        XCTAssertEqual(final.lastTriggerReason, "peerQuestion")
    }

    func testPausedPromptsKeepBoundedManualContextAndResumeOnlyForNewTurns() async throws {
        let mock = Mock()
        let engine = await makeEngine(mock)
        await engine.setAutoPromptEnabled(false)
        await engine.resetSession()
        await engine.configure(brief: nil, userRoleBrief: "研发", peerLanguageMode: .chinese,
                               settings: settings, apiKey: nil)
        for n in 1...30 {
            await engine.ingestTurn(.init(id: "p\(n)", startMS: Int64(n), role: .peer,
                                          text: "暂停期间第\(n)句，发货吗"))
        }
        let pending = await engine.lastBuiltPrompts()
        XCTAssertNil(pending)
        await engine.triggerManualAssist()
        let manual = await engine.currentSnapshot()
        XCTAssertTrue(manual.isManualPrompt)
        await engine.manualLookupOrAsk("刚说到发货了吗？")
        let lookup = await engine.currentSnapshot()
        XCTAssertTrue(lookup.isManualPrompt)
        await engine.sendChatMessage("对方说了什么？")
        let chat = await engine.lastBuiltChatSystemPrompt()
        XCTAssertTrue(chat.contains("暂停期间第30句"))
        XCTAssertEqual(chat.components(separatedBy: "[peer]").count - 1, 20)
        await engine.setAutoPromptEnabled(true)
        // A late annotation for a paused turn may update the caption but must
        // not trigger an answer or be merged into the first new question.
        await engine.ingestTurn(.init(id: "p30", startMS: 30, role: .peer,
                                      text: "暂停期间第30句，发货吗", mentionsMe: true))
        let preserved = await engine.currentSnapshot()
        XCTAssertEqual(preserved, lookup)
        await engine.ingestTurn(.init(startMS: 31, role: .peer, text: "运费多少？"))
        let requests = await mock.requests
        XCTAssertEqual(requests.count, 4)
        let first = try requestPrompts(XCTUnwrap(requests.first))
        XCTAssertTrue(first.user.contains("当前问题：暂停期间第30句"))
        let last = try requestPrompts(XCTUnwrap(requests.last))
        XCTAssertTrue(last.user.contains("运费多少"))
        XCTAssertFalse(last.user.contains("暂停期间"))
        let summaries = await mock.summaries
        XCTAssertTrue(summaries.isEmpty)
    }

    func testPausingStopsAutomaticStreamAndClearsCompletedPrompts() async throws {
        let mock = Mock(holdFirst: true)
        let engine = await makeEngine(mock)
        let (updates, sink) = AsyncStream<CopilotInsightSnapshot>.makeStream()
        await engine.setOnSnapshotUpdate { sink.yield($0) }
        let task = Task { await engine.ingestTurn(.init(startMS: 1, role: .peer, text: "周五出发吗？")) }
        try await eventually { await engine.currentSnapshot().focus == "旧问题" }
        await engine.setAutoPromptEnabled(false)
        await engine.setAutoPromptEnabled(true)
        try await eventually { await mock.cancelled }
        await task.value
        sink.finish()
        var events: [CopilotInsightSnapshot] = []
        for await event in updates { events.append(event) }
        XCTAssertEqual(events.last, CopilotInsightSnapshot())
        XCTAssertFalse(events.contains { !$0.isStreaming && !$0.focus.isEmpty })
        await engine.ingestTurn(.init(startMS: 2, role: .peer, text: "谁来对接？"))
        let result = await engine.currentSnapshot()
        XCTAssertEqual(result.focus, "新问题")
        XCTAssertFalse(result.isManualPrompt)
        await engine.setAutoPromptEnabled(false)
        let cleared = await engine.currentSnapshot()
        XCTAssertEqual(cleared, CopilotInsightSnapshot())
    }

    func testLanguageChangePreservesStreamsAndPausingDoesNotCancelManualWork() async throws {
        enum Source: CaseIterable { case automatic, manual, lookup, chat }
        for source in Source.allCases {
            let mock = Mock(holdFirst: true)
            let engine = MeetingCopilotEngine(workspaceIndexer: WorkspaceIndexer(), store: nil,
                                             streamingTransport: mock, httpTransport: mock)
            await engine.configure(brief: nil, userRoleBrief: "", peerLanguageMode: .chinese,
                                   settings: settings, apiKey: nil)
            let task = Task {
                switch source {
                case .automatic: await engine.ingestTurn(.init(startMS: 1, role: .peer, text: "预算多少？"))
                case .manual: await engine.triggerManualAssist()
                case .lookup: await engine.manualLookupOrAsk("查预算")
                case .chat: await engine.sendChatMessage("谁定的预算？")
                }
            }
            try await eventually {
                if source == .chat { return await engine.currentChatMessages().last?.text == "[FOCUS]旧问题" }
                return await engine.currentSnapshot().focus == "旧问题"
            }
            await engine.configure(brief: nil, userRoleBrief: "", peerLanguageMode: .bilingualAuto,
                                   settings: settings, apiKey: nil)
            if source != .automatic { await engine.setAutoPromptEnabled(false) }
            if source == .chat {
                let chat = await engine.currentChatMessages()
                XCTAssertTrue(chat.last?.isStreaming == true)
            } else {
                let state = await engine.currentSnapshot()
                XCTAssertTrue(state.isStreaming, "\(source)")
                XCTAssertEqual(state.focus, "旧问题")
            }
            await engine.resetSession()
            await task.value
            await engine.triggerManualAssist()
            let next = await engine.lastBuiltPrompts()
            XCTAssertTrue(try XCTUnwrap(next?.system).contains("对方说英语时"))
        }
    }

    func testPausingPromptCancelsInFlightSummary() async throws {
        actor HeldSummary: LLMHTTPTransport {
            var started = false
            var stopped = false
            func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
                started = true
                defer { stopped = true }
                try await Task.sleep(nanoseconds: 20_000_000_000)
                throw URLError(.timedOut)
            }
        }
        let summary = HeldSummary()
        let engine = MeetingCopilotEngine(workspaceIndexer: WorkspaceIndexer(), store: nil,
                                         streamingTransport: Mock(), httpTransport: summary)
        await engine.configure(brief: nil, userRoleBrief: "", peerLanguageMode: .chinese,
                               settings: settings, apiKey: nil)
        for n in 1...19 {
            await engine.ingestTurn(.init(startMS: Int64(n), role: .me, text: "会议进度\(n)"))
        }
        try await eventually { await summary.started }
        await engine.setAutoPromptEnabled(false)
        try await eventually { await summary.stopped }
        let digest = await engine.currentRollingDigest()
        XCTAssertTrue(digest.isEmpty)
    }

    func testTranslationAndLRU() async throws {
        XCTAssertTrue(LiveTranslationService.needsChineseTranslation("How are you?"))
        XCTAssertTrue(LiveTranslationService.needsChineseTranslation("好的，let us start now"))
        XCTAssertFalse(LiveTranslationService.needsChineseTranslation("今天讨论 API 接口"))
        XCTAssertFalse(LiveTranslationService.needsChineseTranslation("12345"))
        let mock = Mock("翻译")
        let service = LiveTranslationService(streamingTransport: mock)
        for i in 0..<256 {
            let result = await service.translateIfNeeded("Hello \(i)", glossary: ["Billing"],
                                                         settings: settings, apiKey: nil)
            XCTAssertEqual(result, "翻译")
        }
        _ = await service.translateIfNeeded(" Hello 0 ", settings: settings, apiKey: nil)
        _ = await service.translateIfNeeded("Hello 256", settings: settings, apiKey: nil)
        let requests = await mock.requests
        XCTAssertEqual(requests.count, 257)
        let body = String(decoding: try XCTUnwrap(requests.first?.httpBody), as: UTF8.self)
        XCTAssertTrue(body.contains("Billing"))
        XCTAssertTrue(body.contains("fast"))
        let kept = await service.cachedTranslation(for: "Hello 0")
        let evicted = await service.cachedTranslation(for: "Hello 1")
        XCTAssertEqual(kept, "翻译")
        XCTAssertNil(evicted)
        await service.clearCache()
        let cleared = await service.cachedTranslation(for: "Hello 0")
        XCTAssertNil(cleared)
    }

    func testTriggerRules() {
        let turns = [0, 20_000, 45_000].map {
            CopilotTurn(startMS: Int64($0), role: .peer, text: "接下来继续")
        }
        func classify(_ turn: CopilotTurn, score: Double = 0) -> CopilotTriggerKind {
            QuestionAndClaimDetector.evaluate(latestTurn: turn, recentTurns: turns, nowMS: 46_000,
                                              workspaceHitScore: score)
        }
        XCTAssertEqual(classify(turns[2]), .longMonologueInterjection)
        XCTAssertEqual(classify(.init(startMS: 46_000, role: .me, text: "怎么做？")), .none)
        XCTAssertEqual(classify(.init(startMS: 46_000, role: .peer, text: "怎么做？", isFinal: false)), .none)
        XCTAssertEqual(classify(.init(startMS: 46_000, role: .peer, text: "上次已经确认")), .technicalOrHistoryClaim)
        XCTAssertEqual(classify(.init(startMS: 46_000, role: .peer, text: "Billing"), score: 5), .technicalOrHistoryClaim)
        XCTAssertEqual(classify(.init(startMS: 46_000, role: .mixed, text: "What about billing")), .peerQuestion)
    }

    func testResetCancelsStreamAndDropsLateUpdates() async throws {
        let mock = Mock(holdFirst: true)
        let engine = await makeEngine(mock)
        let task = Task { await engine.triggerManualAssist() }
        try await eventually { await engine.currentSnapshot().focus == "旧问题" }
        await engine.resetSession()
        try await eventually { await mock.cancelled }
        await task.value
        let snapshot = await engine.currentSnapshot()
        let prompts = await engine.lastBuiltPrompts()
        XCTAssertEqual(snapshot, CopilotInsightSnapshot())
        XCTAssertNil(prompts)
    }
}
