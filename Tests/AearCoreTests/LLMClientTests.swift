import Foundation
import XCTest
@testable import AearCore

final class LLMClientTests: AearTestCase {
    private final class MockTransport: LLMHTTPTransport, @unchecked Sendable {
        private let lock = NSLock()
        private(set) var requests: [URLRequest] = []
        private let handler: @Sendable (URLRequest) throws -> (Data, Int)

        init(handler: @escaping @Sendable (URLRequest) throws -> (Data, Int)) {
            self.handler = handler
        }

        private func record(_ request: URLRequest) {
            lock.lock()
            requests.append(request)
            lock.unlock()
        }

        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            record(request)
            let (data, code) = try handler(request)
            let http = HTTPURLResponse(
                url: request.url ?? URL(string: "https://example.com")!,
                statusCode: code,
                httpVersion: "HTTP/1.1",
                headerFields: nil
            )!
            return (data, http)
        }
    }

    private func chatCompletionJSON(_ content: String) throws -> Data {
        let payload: [String: Any] = [
            "choices": [
                ["message": ["content": content]],
            ],
        ]
        return try JSONSerialization.data(withJSONObject: payload)
    }

    func testLLMSettingsPresetsAndBackwardCompatibleCodable() throws {
        for preset in LLMPreset.allCases {
            XCTAssertFalse(preset.defaultBaseURL.isEmpty)
            XCTAssertFalse(preset.defaultModel.isEmpty)
        }

        var cloud = LLMSettings(enabled: true, preset: .deepseek)
        XCTAssertFalse(cloud.isReady(apiKey: nil))
        XCTAssertFalse(cloud.isReady(apiKey: "   "))
        XCTAssertTrue(cloud.isReady(apiKey: "sk-123456"))

        cloud.applyPreset(.ollama)
        XCTAssertEqual(cloud.baseURL, LLMPreset.ollama.defaultBaseURL)
        XCTAssertEqual(cloud.model, LLMPreset.ollama.defaultModel)
        XCTAssertTrue(cloud.isReady(apiKey: nil))

        // Legacy AppSettings JSON lacking `llm` decodes cleanly with default LLMSettings().
        let legacyJSON = #"{"startRecordingAtLaunch":false,"chunkSeconds":180}"#
        let decoded = try JSONDecoder().decode(AppSettings.self, from: Data(legacyJSON.utf8))
        XCTAssertFalse(decoded.startRecordingAtLaunch)
        XCTAssertEqual(decoded.llm, LLMSettings())
    }

    func testExtractJSONObjectHandlesCodeFencesAndProse() {
        let fenced = """
        好的，这是融合结果：
        ```json
        {"updates":[{"id":42,"text":"今天确认 A-ear 新版本 {v1.2} 上线"}]}
        ```
        请查收。
        """
        let data = LLMClient.extractJSONObject(from: fenced)
        XCTAssertNotNil(data)
        let text = data.map { String(decoding: $0, as: UTF8.self) } ?? ""
        XCTAssertTrue(text.contains("\"id\":42"))
        XCTAssertTrue(text.contains("{v1.2}"))
    }

    func testRefineSegmentsFusesMacAndWatchAndRejectsHallucinatedIDsOrRunawayLength() async throws {
        let runaway = String(repeating: "多", count: 200)
        let responseBody = try chatCompletionJSON("""
        ```json
        {
          "updates": [
            {"id": 10, "text": "今天下午三点在二号会议室对齐 A-ear 发版清单。"},
            {"id": 99999, "text": "幻觉 ID"},
            {"id": 11, "text": "\(runaway)"}
          ]
        }
        ```
        """)
        let transport = MockTransport { _ in (responseBody, 200) }
        let settings = LLMSettings(enabled: true, preset: .deepseek, summaryMaxTokensOverride: 9000, lightMaxTokensOverride: 800)

        let candidates = [
            LLMClient.OverlapCandidate(
                segmentID: 10,
                startMS: 1_765_072_805_000,
                speaker: "我",
                primaryDevice: "Mac",
                primaryText: "今天下午三点在二号会议室对起一耳发版清单",
                alternatives: [
                    .init(device: "Apple Watch", text: "今天下午三点在二号会议室对齐 A-ear 发版清单"),
                ]
            ),
            LLMClient.OverlapCandidate(
                segmentID: 11,
                startMS: 1_765_072_815_000,
                speaker: nil,
                primaryDevice: "Mac",
                primaryText: "好的没问题"
            ),
        ]

        let refinements = try await LLMClient.refineSegments(
            candidates,
            settings: settings,
            apiKey: "sk-test",
            transport: transport
        )

        XCTAssertEqual(try bodyObject(XCTUnwrap(transport.requests.first))["max_tokens"] as? Int, 9000)
        XCTAssertEqual(refinements.count, 1)
        XCTAssertEqual(refinements[0].segmentID, 10)
        XCTAssertEqual(refinements[0].refinedText, "今天下午三点在二号会议室对齐 A-ear 发版清单。")

        let sentBody = String(decoding: try XCTUnwrap(transport.requests.first?.httpBody), as: UTF8.self)
        XCTAssertTrue(sentBody.contains("对起一耳发版清单"))
        XCTAssertTrue(sentBody.contains("重叠参考 [Apple Watch]"))
        XCTAssertEqual(transport.requests.first?.value(forHTTPHeaderField: "Authorization"), "Bearer sk-test")
    }

    func testSummarizeConversationMapsLineNumbersToExactTimestamps() async throws {
        let day = "2026-12-07"
        let start = ms(hour: 10, minute: 0, day: day)
        let seg1 = SegmentRecord(
            id: 101, chunkID: 1, startMS: start + 1_000, endMS: start + 3_000, day: day,
            text: "我们确认一下下周的发版节奏。", speakerID: "spk_self", speakerLabel: "我"
        )
        let seg2 = SegmentRecord(
            id: 102, chunkID: 1, startMS: start + 5_000, endMS: start + 8_000, day: day,
            text: "老张你负责今天把测试环境部署好。", speakerID: "spk_self", speakerLabel: "我"
        )
        let conv = Conversation(startMS: seg1.startMS, endMS: seg2.endMS, segments: [seg1, seg2])

        let responseBody = try chatCompletionJSON("""
        {
          "title": "确认发版节奏与测试部署",
          "summary": "双方确认了发版节奏，并安排老张今日完成测试环境部署。",
          "keyPoints": ["确认下周发版节奏", "今天完成测试环境部署"],
          "actionItems": [
            {"owner": "老张", "task": "今天部署好测试环境", "line": 2},
            {"owner": "", "task": "越界行号也应安全兜底", "line": 99}
          ]
        }
        """)
        let transport = MockTransport { _ in (responseBody, 200) }
        let settings = LLMSettings(enabled: true, preset: .ollama)

        let draft = try await LLMClient.summarizeConversation(
            conv,
            notes: [NoteRecord(createdMS: start + 2_000, day: day, text: "记得检查备份")],
            meetingTitle: "产品周会",
            settings: settings,
            apiKey: nil,
            transport: transport
        )

        XCTAssertEqual(draft.title, "确认发版节奏与测试部署")
        XCTAssertEqual(draft.keyPoints.count, 2)
        XCTAssertEqual(draft.actionItems.count, 2)
        XCTAssertEqual(draft.actionItems[0].owner, "老张")
        XCTAssertEqual(draft.actionItems[0].timeMS, seg2.startMS)
        XCTAssertEqual(draft.actionItems[0].segmentID, 102)
        XCTAssertEqual(draft.actionItems[1].owner, "待定")
        XCTAssertNil(draft.actionItems[1].timeMS)
        XCTAssertNil(draft.actionItems[1].segmentID)
        XCTAssertNil(transport.requests.first?.value(forHTTPHeaderField: "Authorization"))
    }

    func testSummarizeConversationHandlesThinkBlockStringLineAndOmittedArrays() async throws {
        let day = "2026-12-30"
        let start = ms(hour: 20, minute: 38, day: day)
        let seg1 = SegmentRecord(
            id: 201, chunkID: 10, startMS: start + 1_000, endMS: start + 4_000, day: day,
            text: "发版前把防窥屏缩放改好", speakerID: "spk_self", speakerLabel: "我"
        )
        let seg2 = SegmentRecord(
            id: 202, chunkID: 10, startMS: start + 6_000, endMS: start + 9_000, day: day,
            text: "好的，今晚验收", speakerLabel: "对方"
        )
        let conv = Conversation(startMS: seg1.startMS, endMS: seg2.endMS, segments: [seg1, seg2])

        let responseBody = try chatCompletionJSON("""
        <think>
        先分析一下对话内容，里面提到 {防窥屏} 和验收时间。
        </think>
        ```json
        {
          "title": "防窥屏缩放与验收确认",
          "summary": "确认发版前完成防窥屏缩放调整并在今晚验收。",
          "actionItems": [
            {"owner": "我", "task": "完成防窥屏缩放调整", "line": "#1"},
            {"owner": "对方", "task": "今晚完成验收", "line": "[#2]"}
          ]
        }
        ```
        """)
        let transport = MockTransport { _ in (responseBody, 200) }
        let settings = LLMSettings(enabled: true, preset: .ollama)

        let draft = try await LLMClient.summarizeConversation(
            conv,
            settings: settings,
            apiKey: nil,
            transport: transport
        )

        XCTAssertEqual(draft.title, "防窥屏缩放与验收确认")
        XCTAssertTrue(draft.keyPoints.isEmpty)
        XCTAssertEqual(draft.actionItems.count, 2)
        XCTAssertEqual(draft.actionItems[0].segmentID, 201)
        XCTAssertEqual(draft.actionItems[0].timeMS, seg1.startMS)
        XCTAssertEqual(draft.actionItems[1].segmentID, 202)
        XCTAssertEqual(draft.actionItems[1].timeMS, seg2.startMS)

        // Omitting both keyPoints and actionItems (or null) must also succeed when title/summary exist.
        let minimalBody = try chatCompletionJSON("""
        {"title": "简短同步", "summary": "确认无新增待办。", "actionItems": null}
        """)
        let minimalTransport = MockTransport { _ in (minimalBody, 200) }
        let minimalDraft = try await LLMClient.summarizeConversation(
            conv,
            settings: settings,
            apiKey: nil,
            transport: minimalTransport
        )
        XCTAssertEqual(minimalDraft.title, "简短同步")
        XCTAssertTrue(minimalDraft.keyPoints.isEmpty)
        XCTAssertTrue(minimalDraft.actionItems.isEmpty)
    }

    func testSummarizeConversationAssemblesTencentFiveSectionMarkdownAndPlainPreview() async throws {
        let day = "2026-12-30"
        let start = ms(hour: 20, minute: 38, day: day)
        let seg1 = SegmentRecord(
            id: 301, chunkID: 12, startMS: start + 1_000, endMS: start + 5_000, day: day,
            text: "先把 H5 网页样式上线，再核对素材", speakerID: "spk_self", speakerLabel: "我"
        )
        let seg2 = SegmentRecord(
            id: 302, chunkID: 12, startMS: start + 7_000, endMS: start + 11_000, day: day,
            text: "按第一章123加结语单页排布，不拆跳转页", speakerLabel: "对方"
        )
        let conv = Conversation(startMS: seg1.startMS, endMS: seg2.endMS, segments: [seg1, seg2])

        let responseBody = try chatCompletionJSON("""
        {
          "title": "H5 网站样式上线与布局对齐",
          "conclusions": [
            "- 产研侧优先完成 H5 网站框架样式并先行上线，**不等待文案全部定稿**，上线后再逐项核对素材。",
            "对外落地页沿用参考站单页纵向排布，不拆二级跳转页以避免增加点击漏斗。"
          ],
          "sections": [
            {
              "heading": "核心现状与问题梳理：",
              "groups": [
                {
                  "category": "**内容定稿进度受限**",
                  "items": [
                    "**商业化案例仍在修订**：第三章商业化案例尚未最终定稿，后续大段冗余内容将整体精简删除。"
                  ]
                }
              ]
            },
            {
              "heading": "解决方案与推进共识",
              "groups": [
                {
                  "category": "页面结构排布共识",
                  "items": [
                    "单页纵向章节排布：按对外文档第一章各小节与结语从上至下同页呈现，确保阅读连贯性。"
                  ]
                }
              ]
            }
          ],
          "actionItems": [
            {"owner": "我", "task": "完成H5框架样式上线：优先开发并上线网站基础框架，便于后续逐项替换定稿内容", "line": 1}
          ]
        }
        """)
        let transport = MockTransport { _ in (responseBody, 200) }
        let settings = LLMSettings(enabled: true, preset: .ollama)

        let draft = try await LLMClient.summarizeConversation(
            conv,
            settings: settings,
            apiKey: nil,
            transport: transport
        )

        XCTAssertEqual(draft.title, "H5 网站样式上线与布局对齐")
        XCTAssertTrue(draft.keyPoints.isEmpty)
        XCTAssertTrue(draft.summary.hasPrefix("### 核心结论\n- 产研侧优先完成 H5 网站框架样式"))
        XCTAssertTrue(draft.summary.contains("### 核心现状与问题梳理\n- **内容定稿进度受限**\n  - 商业化案例仍在修订："))
        XCTAssertFalse(draft.summary.contains("### 核心现状与问题梳理："))
        XCTAssertFalse(draft.summary.contains("****"))
        XCTAssertFalse(draft.summary.contains("**商业化案例仍在修订**："))
        XCTAssertEqual(draft.actionItems.count, 1)
        XCTAssertEqual(draft.actionItems[0].owner, "我")
        XCTAssertEqual(draft.actionItems[0].segmentID, 301)

        let record = ConversationSummaryRecord(
            day: day,
            conversationStartMS: conv.startMS,
            conversationEndMS: conv.endMS,
            title: draft.title,
            summary: draft.summary,
            keyPoints: draft.keyPoints,
            actionItems: draft.actionItems,
            model: "deepseek-flash"
        )
        XCTAssertTrue(record.hasStructuredMarkdown)
        XCTAssertEqual(record.renderedMarkdown, draft.summary)
        let preview = record.plainPreviewText
        XCTAssertTrue(preview.hasPrefix("产研侧优先完成 H5 网站框架样式并先行上线，不等待文案全部定稿"))
        XCTAssertFalse(preview.contains("###"))
        XCTAssertFalse(preview.contains("**"))
        XCTAssertFalse(preview.contains("内容定稿进度受限"))
    }

    func testLongConversationUsesTwoStageChunkedSummarizationAndPreservesGlobalLineAnchors() async throws {
        let day = "2026-12-14"
        let start = ms(hour: 10, minute: 0, day: day)
        let total = LLMClient.maxSinglePassSegments + 70 // 820 segments -> 2 Stage-1 windows + 1 Stage-2 synthesis
        var segments: [SegmentRecord] = []
        segments.reserveCapacity(total)
        for i in 0..<total {
            let offset = Int64(i) * 4_000
            let isSelf = (i % 2 == 0)
            let seg = SegmentRecord(
                id: Int64(1000 + i),
                chunkID: Int64(1 + i / 100),
                startMS: start + offset,
                endMS: start + offset + 3_000,
                day: day,
                text: "第\(i + 1)句超长会议讨论内容",
                speakerID: isSelf ? "spk_self" : nil,
                speakerLabel: isSelf ? "我" : "对方"
            )
            segments.append(seg)
        }
        let conv = Conversation(startMS: segments[0].startMS, endMS: segments[total - 1].endMS, segments: segments)

        final class CounterBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func next() -> Int {
                lock.lock()
                defer { lock.unlock() }
                value += 1
                return value
            }
        }
        let counter = CounterBox()
        let transport = MockTransport { _ in
            let current = counter.next()
            if current <= 2 {
                let partJSON = try self.chatCompletionJSON("""
                {
                  "summary": "第 \(current) 段讨论核心架构与交付节点。",
                  "keyPoints": ["第 \(current) 段核心要点"],
                  "actionItems": [{"owner": "我", "task": "第 \(current) 段待办", "line": \(current == 1 ? 10 : 815)}]
                }
                """)
                return (partJSON, 200)
            } else {
                let finalJSON = try self.chatCompletionJSON("""
                {
                  "title": "超长架构评审总结",
                  "summary": "合并两段讨论，确认最终架构与交付时间。",
                  "keyPoints": ["确认架构方案", "确认测试计划"],
                  "actionItems": [{"owner": "我", "task": "明天发出最终排期", "line": 815}]
                }
                """)
                return (finalJSON, 200)
            }
        }

        let settings = LLMSettings(
            enabled: true, preset: .ollama, maxTokensOverride: 7000,
            summaryMaxTokensOverride: 9000, lightMaxTokensOverride: 800
        )
        let draft = try await LLMClient.summarizeConversation(conv, settings: settings, apiKey: nil, transport: transport)

        XCTAssertEqual(transport.requests.count, 3, "Expected 2 Stage-1 window digests + 1 Stage-2 synthesis request")
        for request in transport.requests {
            XCTAssertEqual(try bodyObject(request)["max_tokens"] as? Int, 9000)
        }
        XCTAssertEqual(draft.title, "超长架构评审总结")
        XCTAssertEqual(draft.actionItems.count, 1)
        // Global line #815 maps to segments[814] (id 1814) even though it came from Stage-1 window #2!
        XCTAssertEqual(draft.actionItems[0].segmentID, segments[814].id)
        XCTAssertEqual(draft.actionItems[0].timeMS, segments[814].startMS)
    }

    func testStoreRefinementAndSummariesIntegrateWithSearchDayExporterAndPythonReader() throws {
        let store = try Store(url: StorageLayout.databaseURL)
        let day = "2026-12-07"
        let tz = TimeZone(secondsFromGMT: 8 * 3600)!
        let start = ms(hour: 14, minute: 0, day: day)

        var chunk = ChunkRecord(
            startMS: start, durationMS: 300_000, day: day,
            filePath: scratch.appendingPathComponent("meeting.caf").path,
            byteCount: 1024, deviceName: "DJI Mic"
        )
        try store.insertChunk(&chunk)

        try store.recordTranscript(
            TranscriptRecord(chunkID: chunk.id, state: .done, engine: "speechTranscriber", finishedMS: 1),
            segments: [
                SegmentRecord(
                    chunkID: chunk.id, startMS: start + 2_000, endMS: start + 6_000, day: day,
                    text: "今天对起一下一耳的上线排期",
                    speakerID: "spk_self", speakerLabel: "我", speakerSource: .auto
                ),
            ]
        )

        let loaded = try store.segments(onDay: day)
        XCTAssertEqual(loaded.count, 1)
        let segID = loaded[0].id

        try store.updateSegmentRefinement(
            segmentID: segID,
            refinedText: "今天对齐一下 A-ear 的上线排期。",
            model: "deepseek-chat"
        )

        let afterRefine = try store.segments(onDay: day)
        XCTAssertEqual(afterRefine[0].text, "今天对起一下一耳的上线排期")
        XCTAssertEqual(afterRefine[0].refinedText, "今天对齐一下 A-ear 的上线排期。")
        XCTAssertEqual(afterRefine[0].displayText, "今天对齐一下 A-ear 的上线排期。")
        XCTAssertTrue(afterRefine[0].isAIRefined)

        // Search must match tokens that appear only in `refinedText`.
        let hits = try store.searchSegments(query: "A-ear")
        XCTAssertEqual(hits.count, 1)
        XCTAssertEqual(hits[0].id, segID)

        // Cached conversation summary round-trips cleanly.
        let summaryRecord = ConversationSummaryRecord(
            day: day,
            conversationStartMS: afterRefine[0].startMS,
            conversationEndMS: afterRefine[0].endMS,
            title: "对齐 A-ear 上线排期",
            summary: "确认今天对齐 A-ear 上线排期。",
            keyPoints: ["对齐上线排期"],
            actionItems: [ActionItem(owner: "我", task: "确认上线清单", timeMS: afterRefine[0].startMS, segmentID: segID)],
            model: "deepseek-chat",
            updatedMS: start + 10_000
        )
        try store.upsertConversationSummary(summaryRecord)
        let summaries = try store.conversationSummaries(onDay: day)
        XCTAssertEqual(summaries, [summaryRecord])

        // DayExporter writes `displayText` into markdown & JSON.
        let exportedDay = try XCTUnwrap(DayExporter.syncDay(day, from: store, to: StorageLayout.transcriptsDirectory, nowMS: start + 10_000, timeZone: tz))
        let md = try String(contentsOf: exportedDay.transcriptMarkdown, encoding: .utf8)
        XCTAssertTrue(md.contains("今天对齐一下 A-ear 的上线排期。"))
        let handoff = try JSONDecoder().decode(HandoffTranscript.self, from: Data(contentsOf: exportedDay.transcriptJSON))
        XCTAssertEqual(handoff.conversations[0].sentences[0].text, "今天对齐一下 A-ear 的上线排期。")

        // Exported Python script surfaces `refinedText` as `text` (with `rawText`) and searches it.
        let skillOut = try SkillExporter.export(
            to: scratch.appendingPathComponent("skill/a-ear", isDirectory: true),
            config: .init(dataDirectory: StorageLayout.applicationSupportDirectory)
        )
        let readOut = try runPython(skillOut.readerScript, args: ["read", day, "--json"])
        let readJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(readOut.utf8)) as? [String: Any])
        let convs = try XCTUnwrap(readJSON["conversations"] as? [[String: Any]])
        let sents = try XCTUnwrap(convs[0]["sentences"] as? [[String: Any]])
        XCTAssertEqual(sents[0]["text"] as? String, "今天对齐一下 A-ear 的上线排期。")
        XCTAssertEqual(sents[0]["rawText"] as? String, "今天对起一下一耳的上线排期")

        let searchOut = try runPython(skillOut.readerScript, args: ["search", "A-ear", "--days", "0", "--json"])
        let searchJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(searchOut.utf8)) as? [String: Any])
        XCTAssertEqual(searchJSON["count"] as? Int, 1)
    }

    private final class CaptureStreamTransport: LLMStreamingTransport, @unchecked Sendable {
        private let lock = NSLock()
        private(set) var requests: [URLRequest] = []
        private let deltas: [String]
        private let rejectTools: Bool

        init(deltas: [String], rejectTools: Bool = false) {
            self.deltas = deltas
            self.rejectTools = rejectTools
        }

        func stream(_ request: URLRequest) async throws -> AsyncThrowingStream<String, Error> {
            lock.withLock { requests.append(request) }
            if rejectTools, let data = request.httpBody,
               let body = try JSONSerialization.jsonObject(with: data) as? [String: Any], body["tools"] != nil {
                throw LLMError.httpError(400, "tools unsupported")
            }
            return AsyncThrowingStream { continuation in
                for delta in deltas { continuation.yield(delta) }
                continuation.finish()
            }
        }
    }

    private func bodyObject(_ request: URLRequest) throws -> [String: Any] {
        let data = try XCTUnwrap(request.httpBody)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testLLMOverridesApplyAcrossNonStreamStreamAndAgentRequests() async throws {
        let settings = LLMSettings(
            enabled: true,
            preset: .custom,
            baseURL: "https://gw.example.com/v1",
            model: "test-model",
            temperatureOverride: 0.7,
            maxTokensOverride: 8192,
            extraBodyJSON: #"{"reasoning_effort":"none","top_p":0.9}"#,
            extraHeadersJSON: #"{"X-Gateway-Route":"internal"}"#
        )

        let transport = MockTransport { _ in (try! self.chatCompletionJSON("OK"), 200) }
        _ = try await LLMClient.testConnection(settings: settings, apiKey: "sk-test", transport: transport)
        let nonStreamReq = try XCTUnwrap(transport.requests.first)
        let nonStreamBody = try bodyObject(nonStreamReq)
        XCTAssertEqual(try XCTUnwrap(nonStreamBody["temperature"] as? Double), 0.7, accuracy: 0.0001)
        XCTAssertEqual(nonStreamBody["max_tokens"] as? Int, 8192)
        XCTAssertEqual(nonStreamBody["reasoning_effort"] as? String, "none")
        XCTAssertEqual(try XCTUnwrap(nonStreamBody["top_p"] as? Double), 0.9, accuracy: 0.0001)
        XCTAssertNil(nonStreamBody["stream"])
        XCTAssertNotNil(nonStreamBody["messages"])
        XCTAssertEqual(nonStreamReq.value(forHTTPHeaderField: "X-Gateway-Route"), "internal")
        XCTAssertEqual(nonStreamReq.value(forHTTPHeaderField: "Authorization"), "Bearer sk-test")

        let streamTransport = CaptureStreamTransport(deltas: ["OK"])
        let streamed = try await LLMClient.streamComplete(
            settings: settings, apiKey: "sk-test", systemPrompt: "s", userPrompt: "u",
            streamingTransport: streamTransport
        )
        XCTAssertEqual(streamed, "OK")
        let streamReq = try XCTUnwrap(streamTransport.requests.first)
        let streamBody = try bodyObject(streamReq)
        XCTAssertEqual(streamBody["stream"] as? Bool, true)
        XCTAssertEqual(try XCTUnwrap(streamBody["temperature"] as? Double), 0.7, accuracy: 0.0001)
        XCTAssertEqual(streamBody["max_tokens"] as? Int, 8192)
        XCTAssertEqual(streamBody["reasoning_effort"] as? String, "none")

        let agentTransport = CaptureStreamTransport(deltas: ["done"])
        let turn = try await LLMClient.streamAgentTurn(
            settings: settings, apiKey: "sk-test",
            messages: [.system("s"), .user("u")],
            tools: [LLMToolDefinition(name: "lookup", description: "d", parameters: [:])],
            streamingTransport: agentTransport
        )
        XCTAssertEqual(turn.content, "done")
        let agentReq = try XCTUnwrap(agentTransport.requests.first)
        let agentBody = try bodyObject(agentReq)
        XCTAssertEqual(agentBody["stream"] as? Bool, true)
        XCTAssertEqual(agentBody["max_tokens"] as? Int, 8192)
        XCTAssertEqual(agentBody["reasoning_effort"] as? String, "none")
        XCTAssertEqual(agentBody["tool_choice"] as? String, "auto")
        XCTAssertEqual((agentBody["tools"] as? [Any])?.count, 1)
        XCTAssertEqual((agentBody["messages"] as? [Any])?.count, 2)

        var extraWins = settings
        extraWins.temperatureOverride = nil
        extraWins.lightMaxTokensOverride = 750
        extraWins.extraBodyJSON = #"{"temperature":0.55,"max_tokens":1234}"#
        let overrideTransport = MockTransport { _ in (try! self.chatCompletionJSON("OK"), 200) }
        _ = try await LLMClient.testConnection(settings: extraWins, apiKey: "sk-test", transport: overrideTransport)
        let extraBody = try bodyObject(try XCTUnwrap(overrideTransport.requests.first))
        XCTAssertEqual(try XCTUnwrap(extraBody["temperature"] as? Double), 0.55, accuracy: 0.0001)
        XCTAssertEqual(extraBody["max_tokens"] as? Int, 1234)
    }

    func testLightRequestsInheritLegacyLimitUntilExplicitlyOverridden() async throws {
        let legacy = #"{"enabled":true,"preset":"ollama","maxTokensOverride":8192}"#
        var settings = try JSONDecoder().decode(LLMSettings.self, from: Data(legacy.utf8))
        let http = MockTransport { _ in (try self.chatCompletionJSON("OK"), 200) }
        settings.summaryMaxTokensOverride = 9000
        _ = try await LLMClient.testConnection(settings: settings, apiKey: nil, transport: http)
        settings.lightMaxTokensOverride = 800
        _ = try await LLMClient.testConnection(settings: settings, apiKey: nil, transport: http)
        _ = try await LLMClient.compactMeetingTurns(
            previousDigest: "", turnsText: "test", settings: settings, apiKey: nil, transport: http
        )
        let stream = CaptureStreamTransport(deltas: ["OK"])
        _ = try await LLMClient.streamComplete(
            settings: settings, apiKey: nil, systemPrompt: "s", userPrompt: "u", streamingTransport: stream
        )
        _ = try await LLMClient.translateToChinese(
            englishText: "hello", settings: settings, apiKey: nil, streamingTransport: stream
        )
        let agent = CaptureStreamTransport(deltas: ["OK"], rejectTools: true)
        _ = try await LLMClient.streamAgentTurn(
            settings: settings, apiKey: nil, messages: [.user("u")],
            tools: [LLMToolDefinition(name: "lookup", description: "d", parameters: [:])],
            streamingTransport: agent
        )
        XCTAssertEqual(try agent.requests.map { try bodyObject($0)["max_tokens"] as? Int }, [800, 800])
        XCTAssertNil(try bodyObject(XCTUnwrap(agent.requests.last))["tools"])
        settings.lightMaxTokensOverride = nil
        settings.maxTokensOverride = nil
        _ = try await LLMClient.testConnection(settings: settings, apiKey: nil, transport: http)
        XCTAssertEqual(try http.requests.map { try bodyObject($0)["max_tokens"] as? Int }, [8192, 800, 800, 256])
        XCTAssertEqual(try stream.requests.map { try bodyObject($0)["max_tokens"] as? Int }, [800, 800])
    }

    func testMalformedSuccessfulResponsesDescribeFormatWithoutEchoingPayload() async throws {
        let settings = LLMSettings(enabled: true, preset: .ollama)
        let cases = [
            ("", "空响应"),
            ("  data: private-marker", "SSE"),
            ("<html>private-marker</html>", "网页"),
            ("private-marker" + String(repeating: "x", count: 2000), "合法 JSON"),
            (#"{"error":{"message":"Bearer private-marker"}}"#, "error"),
            (#"{"result":"private-marker"}"#, "choices"),
            (#"{"choices":[]}"#, "数组为空"),
            (#"{"choices":[{"delta":"private-marker"}]}"#, "choices[0].message"),
            (#"{"choices":[{"message":{"content":["private-marker"]}}]}"#, "字段类型"),
            (#"{"choices":[{"message":{"content":""}}]}"#, "正文为空")
        ]
        for (payload, expected) in cases {
            let http = MockTransport { _ in (Data(payload.utf8), 200) }
            do {
                _ = try await LLMClient.testConnection(settings: settings, apiKey: nil, transport: http)
                XCTFail("Expected invalidResponse for \(expected)")
            } catch LLMError.invalidResponse(let detail) {
                XCTAssertTrue(detail.contains(expected), detail)
                XCTAssertFalse(detail.contains("private-marker"))
                XCTAssertLessThanOrEqual(detail.count, 200)
            }
        }
    }

    func testLengthLimitReportsTruncationAndPreservesConnectionFallback() async throws {
        let settings = LLMSettings(enabled: true, preset: .ollama)
        let payload = #"{"choices":[{"message":{"reasoning_content":"private-marker","content":""},"finish_reason":"length"}]}"#
        let http = MockTransport { _ in (Data(payload.utf8), 200) }
        _ = try await LLMClient.testConnection(settings: settings, apiKey: nil, transport: http)
        do {
            _ = try await LLMClient.compactMeetingTurns(
                previousDigest: "", turnsText: "test", settings: settings, apiKey: nil, transport: http
            )
            XCTFail("Expected truncation error")
        } catch LLMError.invalidResponse(let detail) {
            XCTAssertTrue(detail.contains("max_tokens"))
            XCTAssertFalse(detail.contains("private-marker"))
        }
    }

    func testLLMInvalidOverridesFailBeforeNetwork() async throws {
        var configs: [LLMSettings] = []
        func make(_ mutate: (inout LLMSettings) -> Void) -> LLMSettings {
            var s = LLMSettings(enabled: true, preset: .custom, baseURL: "https://gw.example.com/v1", model: "m")
            mutate(&s)
            return s
        }
        configs.append(make { $0.extraBodyJSON = "{bad" })
        configs.append(make { $0.extraBodyJSON = "[1,2]" })
        configs.append(make { $0.extraHeadersJSON = #"{"X-Num":123}"# })
        configs.append(make { $0.temperatureOverride = 2.5 })
        configs.append(make { $0.maxTokensOverride = 0 })
        configs.append(make { $0.summaryMaxTokensOverride = -1 })
        configs.append(make { $0.lightMaxTokensOverride = 0 })

        for settings in configs {
            XCTAssertNotNil(settings.requestOverridesError)
            XCTAssertThrowsError(try settings.validateRequestOverrides()) { error in
                guard case LLMError.invalidConfig = error else {
                    return XCTFail("expected invalidConfig, got \(error)")
                }
            }
            let http = MockTransport { _ in (Data(), 200) }
            do {
                _ = try await LLMClient.testConnection(settings: settings, apiKey: "sk", transport: http)
                XCTFail("expected invalidConfig throw")
            } catch LLMError.invalidConfig {}
            XCTAssertTrue(http.requests.isEmpty)

            let stream = CaptureStreamTransport(deltas: ["unexpected"])
            do {
                _ = try await LLMClient.streamComplete(
                    settings: settings, apiKey: "sk", systemPrompt: "s", userPrompt: "u",
                    streamingTransport: stream
                )
                XCTFail("expected invalidConfig throw on stream")
            } catch LLMError.invalidConfig {}
            XCTAssertTrue(stream.requests.isEmpty)
        }
    }

    func testLLMSettingsAdvancedFieldsCodableCompatibility() throws {
        let legacy = #"{"enabled":true,"preset":"custom","baseURL":"https://gw.example.com/v1","model":"m"}"#
        let decodedLegacy = try JSONDecoder().decode(LLMSettings.self, from: Data(legacy.utf8))
        XCTAssertNil(decodedLegacy.temperatureOverride)
        XCTAssertNil(decodedLegacy.maxTokensOverride)
        XCTAssertNil(decodedLegacy.summaryMaxTokensOverride)
        XCTAssertNil(decodedLegacy.lightMaxTokensOverride)
        XCTAssertEqual(decodedLegacy.extraBodyJSON, "")
        XCTAssertEqual(decodedLegacy.extraHeadersJSON, "")
        XCTAssertEqual(decodedLegacy.effectiveTemperature(0.25), 0.25, accuracy: 0.0001)
        XCTAssertEqual(decodedLegacy.effectiveMaxTokens(4096), 4096)

        let explicitNull = #"{"temperatureOverride":null,"maxTokensOverride":null,"summaryMaxTokensOverride":null,"lightMaxTokensOverride":null}"#
        let decodedNull = try JSONDecoder().decode(LLMSettings.self, from: Data(explicitNull.utf8))
        XCTAssertNil(decodedNull.temperatureOverride)
        XCTAssertNil(decodedNull.maxTokensOverride)
        XCTAssertNil(decodedNull.summaryMaxTokensOverride)
        XCTAssertNil(decodedNull.lightMaxTokensOverride)

        var full = LLMSettings(
            enabled: true, preset: .custom, baseURL: "https://gw.example.com/v1", model: "m",
            temperatureOverride: 0.3, maxTokensOverride: 12000,
            summaryMaxTokensOverride: 24000, lightMaxTokensOverride: 600,
            extraBodyJSON: #"{"reasoning_effort":"none"}"#, extraHeadersJSON: #"{"X-A":"b"}"#
        )
        let data = try JSONEncoder().encode(full)
        XCTAssertEqual(try JSONDecoder().decode(LLMSettings.self, from: data), full)
        full.applyPreset(.ollama)
        XCTAssertEqual(full.extraBodyJSON, #"{"reasoning_effort":"none"}"#)
        XCTAssertEqual(full.temperatureOverride, 0.3)
        XCTAssertEqual(full.summaryMaxTokensOverride, 24000)
        XCTAssertEqual(full.lightMaxTokensOverride, 600)
    }

    func testStreamingRequestsPreserveAcceptHeaderAndMergeThinkingControls() async throws {
        let settings = LLMSettings(
            enabled: true,
            preset: .qwen,
            model: "qwen-plus",
            copilotModel: "qwen-turbo",
            lightMaxTokensOverride: 900,
            extraBodyJSON: #"{"enable_thinking":true,"top_p":0.85}"#,
            extraHeadersJSON: #"{"Accept":"application/json","X-Route":"canary"}"#
        )

        let stream = CaptureStreamTransport(deltas: ["OK"])
        _ = try await LLMClient.streamComplete(
            settings: settings, apiKey: "sk-test", systemPrompt: "s", userPrompt: "u",
            streamingTransport: stream
        )
        let streamReq = try XCTUnwrap(stream.requests.first)
        XCTAssertEqual(streamReq.value(forHTTPHeaderField: "Accept"), "text/event-stream, application/json")
        XCTAssertEqual(streamReq.value(forHTTPHeaderField: "X-Route"), "canary")

        let agent = CaptureStreamTransport(deltas: ["OK"])
        _ = try await LLMClient.streamAgentTurn(
            settings: settings, apiKey: "sk-test",
            messages: [.user("u")],
            disableThinking: true,
            streamingTransport: agent
        )
        let agentReq = try XCTUnwrap(agent.requests.first)
        XCTAssertEqual(agentReq.value(forHTTPHeaderField: "Accept"), "text/event-stream, application/json")
        XCTAssertEqual(agentReq.value(forHTTPHeaderField: "X-Route"), "canary")
        let agentBody = try bodyObject(agentReq)
        XCTAssertEqual(agentBody["max_tokens"] as? Int, 900)
        // Explicit extraBodyJSON wins over automatic disableThinking injection.
        XCTAssertEqual(agentBody["enable_thinking"] as? Bool, true)
        XCTAssertEqual(try XCTUnwrap(agentBody["top_p"] as? Double), 0.85, accuracy: 0.0001)
    }

    private func runPython(_ script: URL, args: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", script.path] + args
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()
        process.waitUntilExit()
        let out = String(decoding: stdout.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let err = String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertEqual(process.terminationStatus, 0, "python3 failed: \(err)")
        return out
    }
}
