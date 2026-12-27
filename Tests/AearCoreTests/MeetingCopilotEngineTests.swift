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
            if manual { await engine.manualLookupOrAsk("invoiceLookup") }
            else { await engine.ingestTurn(.init(startMS: DayTime.nowMS(), role: .peer, text: "invoiceLookup？")) }
            let prompts = await engine.lastBuiltPrompts()
            let user = try XCTUnwrap(prompts?.user)
            XCTAssertTrue(user.contains("<retrieved_evidence>"))
            XCTAssertTrue(user.contains("4321"))
            XCTAssertTrue(user.contains("历史评审"))
            let snapshot = await engine.currentSnapshot()
            XCTAssertGreaterThanOrEqual(snapshot.evidence?.citations.count ?? 0, 2)
        }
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
