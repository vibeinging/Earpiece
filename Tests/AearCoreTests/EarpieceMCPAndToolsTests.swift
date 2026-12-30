import Foundation
import XCTest
@testable import AearCore

final class EarpieceMCPAndToolsTests: XCTestCase {
    private func makeFixture(startAt: Int64? = nil) throws -> (root: URL, store: Store, day: String, startMS: Int64, liveURL: URL) {
        let root = URL(fileURLWithPath: "/tmp/earpiece-mcp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = try Store(url: root.appendingPathComponent("earpiece.sqlite3"))
        let now = DayTime.nowMS()
        let startMS = startAt ?? (now - 600_000)
        let day = DayTime.dayKey(forMS: startMS)

        try store.upsertSpeaker(.init(id: "spk_self", name: "我", isSelf: true, source: .manual, updatedMS: now))
        try store.upsertSpeaker(.init(id: "spk_yuyang", name: "于阳", isSelf: false, source: .manual, updatedMS: now))

        var chunk = ChunkRecord(startMS: startMS, durationMS: 60_000, day: day,
                                filePath: root.appendingPathComponent("c1.m4a").path, byteCount: 128)
        try store.insertChunk(&chunk)
        try store.saveDraftSegments([
            SegmentRecord(chunkID: chunk.id, startMS: startMS, endMS: startMS + 4000, day: day,
                          text: "零机平台需要补建需求并关联测试用例", speakerID: "spk_yuyang", speakerLabel: "于阳"),
            SegmentRecord(chunkID: chunk.id, startMS: startMS + 5000, endMS: startMS + 9000, day: day,
                          text: "好的，我明天在群里确认零机平台一级模块归属", speakerID: "spk_self", speakerLabel: "我"),
        ], forChunkID: chunk.id)

        try store.upsertConversationSummary(.init(
            day: day,
            conversationStartMS: startMS,
            conversationEndMS: startMS + 9000,
            title: "零机平台发版确认",
            summary: "于阳指出零机平台需要挂接需求单。",
            keyPoints: ["零机平台需补建需求"],
            actionItems: [.init(id: "a1", owner: "我", task: "确认零机平台模块归属", timeMS: startMS + 5000)],
            model: "mock"
        ))

        let liveURL = root.appendingPathComponent("live.json")
        let livePayload: [String: Any] = [
            "updatedAtMS": now,
            "day": day,
            "utterances": [
                [
                    "startMS": now - 2000,
                    "text": "Let us double check the release timeline.",
                    "translatedText": "我们再核对一下发布排期。",
                    "isFinal": true,
                    "track": "peer",
                    "speakerName": "于阳",
                ],
            ],
        ]
        let liveData = try JSONSerialization.data(withJSONObject: livePayload)
        try liveData.write(to: liveURL)
        return (root, store, day, startMS, liveURL)
    }

    func testNotesUpdateSummarySpeakerAndLiveTools() async throws {
        let fx = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fx.root) }

        // 1. read_live_transcript reads live.json + recent committed SQLite segments
        let liveTool = PiReadLiveTranscriptTool(store: fx.store, liveSnapshotURL: fx.liveURL)
        let liveRes = await liveTool.execute(arguments: ["minutes": .int(30)])
        XCTAssertFalse(liveRes.isError)
        XCTAssertTrue(liveRes.content.contains("我们再核对一下发布排期"))
        XCTAssertTrue(liveRes.content.contains("于阳"))
        XCTAssertTrue(liveRes.content.contains("零机平台需要补建需求"))

        // 2. search_by_speaker lists speakers when empty and filters accurately by speaker
        let speakerTool = PiSearchBySpeakerTool(store: fx.store)
        let listRes = await speakerTool.execute(arguments: [:])
        XCTAssertFalse(listRes.isError)
        XCTAssertTrue(listRes.content.contains("于阳"))
        XCTAssertTrue(listRes.content.contains("我"))

        let yuyangRes = await speakerTool.execute(arguments: ["speaker": .string("于阳")])
        XCTAssertFalse(yuyangRes.isError)
        XCTAssertTrue(yuyangRes.content.contains("零机平台需要补建需求"))
        XCTAssertFalse(yuyangRes.content.contains("我明天在群里确认"))

        // 3. manage_notes add / list / delete
        let notesTool = PiManageNotesTool(store: fx.store)
        let addNote = await notesTool.execute(arguments: [
            "action": .string("add"),
            "day": .string(fx.day),
            "conversation_start_ms": .int(fx.startMS),
            "text": .string("对生产用户无影响，走常规发版流程"),
        ])
        XCTAssertFalse(addNote.isError)
        XCTAssertTrue(addNote.content.contains("Saved note"))

        let listNotes = await notesTool.execute(arguments: ["action": .string("list"), "query": .string("常规发版")])
        XCTAssertFalse(listNotes.isError)
        XCTAssertTrue(listNotes.content.contains("对生产用户无影响"))

        let savedNotes = try fx.store.notes(onDay: fx.day)
        XCTAssertEqual(savedNotes.count, 1)
        let delNote = await notesTool.execute(arguments: ["action": .string("delete"), "id": .int(savedNotes[0].id)])
        XCTAssertFalse(delNote.isError)
        XCTAssertTrue(try fx.store.notes(onDay: fx.day).isEmpty)

        // 4. update_meeting_summary batch homophone fix across title, summary, keyPoints, actionItems, and transcript
        let updateTool = PiUpdateMeetingSummaryTool(store: fx.store)
        let updateRes = await updateTool.execute(arguments: [
            "day": .string(fx.day),
            "conversation_start_ms": .int(fx.startMS),
            "replacements": .array([
                .object(["find": .string("零机"), "replace": .string("灵机")]),
            ]),
            "fix_transcript": .bool(true),
        ])
        XCTAssertFalse(updateRes.isError)
        XCTAssertTrue(updateRes.content.contains("《灵机平台发版确认》"))
        XCTAssertTrue(updateRes.content.contains("fixed 2 transcript segment"))

        let updatedSum = try XCTUnwrap(try fx.store.conversationSummaries(onDay: fx.day).first)
        XCTAssertEqual(updatedSum.title, "灵机平台发版确认")
        XCTAssertTrue(updatedSum.summary.contains("灵机平台"))
        XCTAssertEqual(updatedSum.keyPoints, ["灵机平台需补建需求"])
        XCTAssertEqual(updatedSum.actionItems.first?.task, "确认灵机平台模块归属")

        let updatedSegs = try fx.store.segments(onDay: fx.day)
        XCTAssertTrue(updatedSegs.allSatisfy { $0.displayText.contains("灵机平台") })
    }

    func testMCPServerJSONRPCProtocolEndToEnd() async throws {
        let fx = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fx.root) }

        let server = EarpieceMCPServer.makeDefault(store: fx.store, liveSnapshotURL: fx.liveURL)

        func send(_ obj: [String: Any]) async throws -> [String: Any]? {
            let data = try JSONSerialization.data(withJSONObject: obj)
            guard let respData = await server.handleMessageData(data) else { return nil }
            return try JSONSerialization.jsonObject(with: respData) as? [String: Any]
        }

        // 1. initialize handshake
        let rawInit = try await send([
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": ["protocolVersion": "2025-03-26", "capabilities": [:], "clientInfo": ["name": "codex", "version": "1.0"]],
        ])
        let initResp = try XCTUnwrap(rawInit)
        let initResult = try XCTUnwrap(initResp["result"] as? [String: Any])
        XCTAssertEqual(initResult["protocolVersion"] as? String, "2025-03-26")
        let serverInfo = try XCTUnwrap(initResult["serverInfo"] as? [String: Any])
        XCTAssertEqual(serverInfo["name"] as? String, "earpiece")

        // 2. notification returns nil (no stdout message)
        let notifResp = try await send([
            "jsonrpc": "2.0",
            "method": "notifications/initialized",
        ])
        XCTAssertNil(notifResp)

        // 3. tools/list advertises all Earpiece MCP tools with inputSchema
        let rawList = try await send(["jsonrpc": "2.0", "id": 2, "method": "tools/list"])
        let listResp = try XCTUnwrap(rawList)
        let listResult = try XCTUnwrap(listResp["result"] as? [String: Any])
        let listedTools = try XCTUnwrap(listResult["tools"] as? [[String: Any]])
        let names = Set(listedTools.compactMap { $0["name"] as? String })
        XCTAssertTrue(names.contains("read_live_transcript"))
        XCTAssertTrue(names.contains("search_meetings"))
        XCTAssertTrue(names.contains("read_meeting"))
        XCTAssertTrue(names.contains("search_by_speaker"))
        XCTAssertTrue(names.contains("manage_todos"))
        XCTAssertTrue(names.contains("manage_notes"))
        XCTAssertTrue(names.contains("update_meeting_summary"))
        #if os(macOS)
        XCTAssertTrue(names.contains("calendar"))
        XCTAssertTrue(names.contains("schedule_reminder"))
        #endif

        // 4. tools/call -> manage_todos add & list
        let rawCallAdd = try await send([
            "jsonrpc": "2.0",
            "id": 3,
            "method": "tools/call",
            "params": [
                "name": "manage_todos",
                "arguments": [
                    "action": "add",
                    "task": "Codex MCP 自动创建的待办",
                    "owner": "我",
                ],
            ],
        ])
        let callAdd = try XCTUnwrap(rawCallAdd)
        let callResult = try XCTUnwrap(callAdd["result"] as? [String: Any])
        XCTAssertEqual(callResult["isError"] as? Bool, false)
        let content = try XCTUnwrap(callResult["content"] as? [[String: Any]])
        XCTAssertTrue((content.first?["text"] as? String)?.contains("Added 1 todo") == true)
        XCTAssertEqual(try fx.store.manualTodos().count, 1)

        // 5. Unknown method returns -32601
        let rawUnknown = try await send(["jsonrpc": "2.0", "id": 4, "method": "foo/bar"])
        let unknownResp = try XCTUnwrap(rawUnknown)
        let errObj = try XCTUnwrap(unknownResp["error"] as? [String: Any])
        XCTAssertEqual(errObj["code"] as? Int, -32601)
    }

    func testSummaryEditSelectsOnlyRequestedMeetingOrLatestWhenOmitted() async throws {
        let morning = try XCTUnwrap(DayTime.dayStartMS(forDay: "2026-12-15")) + 9 * 3_600_000
        let fx = try makeFixture(startAt: morning)
        defer { try? FileManager.default.removeItem(at: fx.root) }
        let afternoon = morning + 6 * 3_600_000
        var chunk = ChunkRecord(startMS: afternoon, durationMS: 60_000, day: fx.day,
                                filePath: fx.root.appendingPathComponent("c2.m4a").path, byteCount: 128)
        try fx.store.insertChunk(&chunk)
        try fx.store.saveDraftSegments([
            SegmentRecord(chunkID: chunk.id, startMS: afternoon, endMS: afternoon + 4000,
                          day: fx.day, text: "零机平台下午讨论"),
        ], forChunkID: chunk.id)
        let original = try fx.store.conversationSummaries(onDay: fx.day)
        let segments = try fx.store.segments(onDay: fx.day)
        let tool = PiUpdateMeetingSummaryTool(store: fx.store)
        for invalid in [JSONValue.int(morning + 1), .string("invalid"), .null, .double(Double(morning) + 0.5), .double(1e40)] {
            let result = await tool.execute(arguments: [
                "day": .string(fx.day), "conversation_start_ms": invalid, "title": .string("改错会议"),
            ])
            XCTAssertTrue(result.isError)
        }
        XCTAssertEqual(try fx.store.conversationSummaries(onDay: fx.day), original)
        let result = await tool.execute(arguments: [
            "day": .string(fx.day), "conversation_start_ms": .int(afternoon), "title": .string("下午场"),
            "replacements": .array([.object(["find": .string("零机"), "replace": .string("灵机")])]),
            "fix_transcript": .bool(true),
        ])
        XCTAssertFalse(result.isError, result.content)
        let summaries = try fx.store.conversationSummaries(onDay: fx.day)
        XCTAssertEqual(summaries.count, 2)
        XCTAssertEqual(summaries.first, original.first)
        XCTAssertEqual(summaries.last?.conversationStartMS, afternoon)
        XCTAssertEqual(summaries.last?.title, "下午场")
        let edited = try fx.store.segments(onDay: fx.day)
        XCTAssertEqual(edited.prefix(2), segments.prefix(2))
        XCTAssertEqual(edited.last?.displayText, "灵机平台下午讨论")

        try fx.store.deleteConversationSummary(day: fx.day, conversationStartMS: afternoon)
        let latest = await tool.execute(arguments: ["day": .string(fx.day), "title": .string("最新场")])
        XCTAssertFalse(latest.isError)
        let after = try fx.store.conversationSummaries(onDay: fx.day)
        XCTAssertEqual(after.first, original.first)
        XCTAssertEqual(after.last?.conversationStartMS, afternoon)
        XCTAssertEqual(after.last?.title, "最新场")
    }

    func testAdjacentMeetingStartBoundsTranscriptEdits() async throws {
        let fx = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fx.root) }
        let second = fx.startMS + 5000
        try fx.store.upsertConversationSummary(.init(
            day: fx.day, conversationStartMS: second, conversationEndMS: second + 4000,
            title: "下一场", summary: "零机", keyPoints: [], actionItems: [], model: "mock"
        ))
        let reader = PiReadMeetingTool(store: fx.store)
        let latest = await reader.execute(arguments: ["day": .string(fx.day)])
        XCTAssertTrue(latest.content.contains("下一场"))
        XCTAssertFalse(latest.content.contains("补建需求并关联测试用例"))
        let missing = await reader.execute(arguments: [
            "day": .string(fx.day), "conversation_start_ms": .int(second + 1),
        ])
        XCTAssertTrue(missing.isError)
        let edit = await PiUpdateMeetingSummaryTool(store: fx.store).execute(arguments: [
            "day": .string(fx.day), "conversation_start_ms": .int(fx.startMS),
            "replacements": .array([.object(["find": .string("零机"), "replace": .string("灵机")])]),
            "fix_transcript": .bool(true),
        ])
        XCTAssertFalse(edit.isError, edit.content)
        XCTAssertEqual(try fx.store.segments(onDay: fx.day).map(\.displayText), [
            "灵机平台需要补建需求并关联测试用例", "好的，我明天在群里确认零机平台一级模块归属",
        ])
        XCTAssertEqual(try fx.store.conversationSummaries(onDay: fx.day).last?.summary, "零机")
    }

    func testSummaryAndTranscriptUpdatesRollBackTogether() async throws {
        let fx = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fx.root) }
        let original = try fx.store.conversationSummaries(onDay: fx.day)
        let segments = try fx.store.segments(onDay: fx.day)
        let second = try XCTUnwrap(segments.dropFirst().first)
        try fx.store.db.execute("""
            CREATE TRIGGER fail_second_segment BEFORE UPDATE OF refinedText ON segments
            WHEN OLD.id = \(second.id) BEGIN SELECT RAISE(ABORT, 'forced failure'); END
            """)
        let callbacks = EventBox<Bool>()
        let tool = PiUpdateMeetingSummaryTool(store: fx.store, onStoreMutated: { callbacks.push(true) })
        let result = await tool.execute(arguments: [
            "day": .string(fx.day), "conversation_start_ms": .int(fx.startMS),
            "replacements": .array([.object(["find": .string("零机"), "replace": .string("灵机")])]),
            "fix_transcript": .bool(true),
        ])
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.content.contains("forced failure"), result.content)
        XCTAssertTrue(callbacks.items.isEmpty)
        XCTAssertEqual(try fx.store.conversationSummaries(onDay: fx.day), original)
        XCTAssertEqual(try fx.store.segments(onDay: fx.day), segments)
    }

    func testNotesFilterDayAndQueryBeforeLimit() async throws {
        let fx = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fx.root) }
        var matching = NoteRecord(createdMS: 1, day: "2026-12-15", text: "notes 目标")
        var unrelated = NoteRecord(createdMS: 2, day: "2026-12-15", text: "无关")
        var otherDay = NoteRecord(createdMS: 3, day: "2026-12-16", text: "notes 跨天")
        try fx.store.insertNote(&matching)
        try fx.store.insertNote(&unrelated)
        try fx.store.insertNote(&otherDay)
        let result = await PiManageNotesTool(store: fx.store).execute(arguments: [
            "action": .string("list"), "query": .string("notes"), "day": .string(matching.day), "limit": .int(1),
        ])
        XCTAssertFalse(result.isError)
        XCTAssertTrue(result.content.contains(matching.text))
        XCTAssertFalse(result.content.contains(unrelated.text))
        XCTAssertFalse(result.content.contains(otherDay.text))
    }

    func testExplicitTodoAddsKeepDistinctIssueNumbers() async throws {
        let fx = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fx.root) }
        let tool = PiManageTodosTool(store: fx.store)
        let result = await tool.execute(arguments: [
            "action": .string("add"),
            "items": .array(["检查订单 20261201", "检查订单 20261202", "检查订单  20261201"].map {
                .object(["task": .string($0)])
            }),
        ])
        XCTAssertFalse(result.isError)
        XCTAssertTrue(result.content.contains("Added 2"))
        XCTAssertTrue(result.content.contains("Skipped 1"))
        XCTAssertEqual(Set(try fx.store.manualTodos().map(\.task)), ["检查订单 20261201", "检查订单 20261202"])
    }

    func testTwoTodoClientsPreserveConcurrentAddCompleteAndDelete() async throws {
        let fx = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fx.root) }
        let second = try Store(url: fx.root.appendingPathComponent("earpiece.sqlite3"))
        let a = PiManageTodosTool(store: fx.store)
        let b = PiManageTodosTool(store: second)

        func runPair(_ task: String, _ other: [String: JSONValue]) async {
            async let first = a.execute(arguments: ["action": .string("add"), "task": .string(task)])
            async let second = b.execute(arguments: other)
            for result in await [first, second] { XCTAssertFalse(result.isError, result.content) }
        }

        await runPair("检查入库日志", ["action": .string("add"), "task": .string("预约会议室")])
        let initial = try fx.store.manualTodos()
        XCTAssertEqual(initial.count, 2)
        let complete = try XCTUnwrap(initial.first { $0.task == "检查入库日志" })
        let delete = try XCTUnwrap(initial.first { $0.task == "预约会议室" })
        await runPair("同步排期", ["action": .string("complete"), "id": .string("manual:\(complete.id)")])
        await runPair("提交预算", ["action": .string("delete"), "id": .string("manual:\(delete.id)")])
        let final = try second.manualTodos()
        XCTAssertEqual(Set(final.map(\.task)), ["检查入库日志", "同步排期", "提交预算"])
        XCTAssertEqual(final.first { $0.id == complete.id }?.isDone, true)
    }

    func testFailedManualTodoSaveRollsBackAIChangesInSameBatch() async throws {
        let fx = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fx.root) }
        let manual = ManualTodoRecord(task: "复查进度")
        try fx.store.saveManualTodos([manual])
        try fx.store.db.execute("""
            CREATE TRIGGER fail_manual_save BEFORE INSERT ON meta
            WHEN NEW.key = 'manual_todos' BEGIN SELECT RAISE(ABORT, 'forced failure'); END
            """)
        let callbacks = EventBox<Bool>()
        let tool = PiManageTodosTool(store: fx.store, onTodosMutated: { callbacks.push(true) })
        let result = await tool.execute(arguments: [
            "action": .string("complete"),
            "ids": .array([.string("ai:\(fx.day):\(fx.startMS):a1"), .string("manual:\(manual.id)")]),
        ])
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.content.contains("forced failure"), result.content)
        XCTAssertTrue(callbacks.items.isEmpty)
        XCTAssertEqual(try fx.store.manualTodos(), [manual])
        XCTAssertEqual(try fx.store.conversationSummaries(onDay: fx.day).first?.actionItems.first?.isDone, false)
    }

    func testCancelledToolsRejectWritesBeforeAccessingStores() async throws {
        let fx = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fx.root) }
        let original = try fx.store.conversationSummaries(onDay: fx.day)
        var tools: [any PiAgentTool] = [
            PiManageTodosTool(store: fx.store), PiManageNotesTool(store: fx.store), PiUpdateMeetingSummaryTool(store: fx.store),
        ]
        #if os(macOS)
        tools += [PiCalendarTool(), PiScheduleReminderTool()]
        #endif
        let args: [String: JSONValue] = [
            "action": .string("add"), "day": .string(fx.day),
            "task": .string("取消"), "text": .string("取消"), "title": .string("取消"),
        ]
        for tool in tools {
            let result = await Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return await tool.execute(arguments: args)
            }.value
            XCTAssertEqual(result, .cancelled)
        }
        XCTAssertTrue(try fx.store.manualTodos().isEmpty)
        XCTAssertTrue(try fx.store.notes(onDay: fx.day).isEmpty)
        XCTAssertEqual(try fx.store.conversationSummaries(onDay: fx.day), original)
    }
}
