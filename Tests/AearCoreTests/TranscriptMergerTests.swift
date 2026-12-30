import Foundation
import XCTest
@testable import AearCore

final class TranscriptMergerTests: AearTestCase {
    private let day = "2026-12-07"
    private let baseMS: Int64 = 1_765_072_800_000

    private func makeChunk(id: Int64, startOffsetMS: Int64, durationMS: Int64, device: String) -> ChunkRecord {
        ChunkRecord(
            id: id,
            startMS: baseMS + startOffsetMS,
            durationMS: durationMS,
            day: day,
            filePath: "/tmp/chunk-\(id).m4a",
            byteCount: 1024,
            deviceName: device
        )
    }

    private func makeSeg(
        id: Int64,
        chunkID: Int64,
        startOffsetMS: Int64,
        endOffsetMS: Int64,
        text: String,
        speakerID: String? = nil,
        speakerLabel: String? = nil,
        speakerSource: LabelSource? = nil,
        speakerScore: Double? = nil
    ) -> SegmentRecord {
        SegmentRecord(
            id: id,
            chunkID: chunkID,
            startMS: baseMS + startOffsetMS,
            endMS: baseMS + endOffsetMS,
            day: day,
            text: text,
            speakerID: speakerID,
            speakerLabel: speakerLabel,
            speakerSource: speakerSource,
            speakerScore: speakerScore
        )
    }

    func testSourceTierClassification() {
        XCTAssertEqual(RecordingSourceTier.classify(deviceName: "DJI Mic"), .mac)
        XCTAssertEqual(RecordingSourceTier.classify(deviceName: "MacBook Pro 麦克风"), .mac)
    }

    func testSameUtteranceWithHomophonePrefersPunctuatedTranscript() {
        let mac = makeChunk(id: 1, startOffsetMS: 0, durationMS: 300_000, device: "DJI Mic")
        let usb = makeChunk(id: 2, startOffsetMS: 0, durationMS: 300_000, device: "USB Mic")

        let macSeg = makeSeg(id: 10, chunkID: 1, startOffsetMS: 5_000, endOffsetMS: 9_000, text: "今天下午三点半我们去二号会议室对齐发版清单。")
        let usbSeg = makeSeg(id: 11, chunkID: 2, startOffsetMS: 5_400, endOffsetMS: 9_200, text: "今天下午三点半我们去二号会议室对起发版清单")

        let plan = TranscriptMerger.plan(segments: [macSeg, usbSeg], chunks: [mac, usb])
        XCTAssertEqual(plan.canonicalSegments.count, 1)
        XCTAssertEqual(plan.canonicalSegments[0].id, 10)
        XCTAssertNil(plan.canonicalSegments[0].mergedSources)
        XCTAssertEqual(plan.mergedInto, [11: 10])
    }

    func testMoreCompleteUSBUtteranceOverridesTruncatedMacAndInheritsSpeaker() {
        let mac = makeChunk(id: 1, startOffsetMS: 0, durationMS: 300_000, device: "MacBook Pro 麦克风")
        let usb = makeChunk(id: 2, startOffsetMS: 0, durationMS: 300_000, device: "USB Mic")

        // Mac picked up only the end cleanly with a voiceprint match; USB heard the full sentence.
        let macSeg = makeSeg(
            id: 20, chunkID: 1, startOffsetMS: 12_000, endOffsetMS: 15_000,
            text: "发版没问题。",
            speakerID: "spk_self", speakerLabel: "我", speakerSource: .auto, speakerScore: 0.88
        )
        let usbSeg = makeSeg(
            id: 21, chunkID: 2, startOffsetMS: 10_000, endOffsetMS: 15_200,
            text: "我先去楼下拿一下测试机，回来之后发版没问题。"
        )

        let plan = TranscriptMerger.plan(segments: [macSeg, usbSeg], chunks: [mac, usb])
        XCTAssertEqual(plan.canonicalSegments.count, 1)
        XCTAssertEqual(plan.canonicalSegments[0].id, 21)
        XCTAssertEqual(plan.canonicalSegments[0].speakerID, "spk_self")
        XCTAssertEqual(plan.canonicalSegments[0].speakerLabel, "我")
        XCTAssertEqual(plan.canonicalSegments[0].speakerSource, .auto)
        XCTAssertNil(plan.canonicalSegments[0].mergedSources)
        XCTAssertEqual(plan.mergedInto, [20: 21])
    }

    func testOneToManySentenceSplittingInBothDirections() {
        let mac = makeChunk(id: 1, startOffsetMS: 0, durationMS: 300_000, device: "DJI Mic")
        let usb = makeChunk(id: 2, startOffsetMS: 0, durationMS: 300_000, device: "USB Mic")

        // Direction A: Mac split into 2 clean sentences, USB emitted 1 run-on sentence.
        let mac1 = makeSeg(id: 30, chunkID: 1, startOffsetMS: 1_000, endOffsetMS: 3_500, text: "先把接口文档发出来。")
        let mac2 = makeSeg(id: 31, chunkID: 1, startOffsetMS: 3_600, endOffsetMS: 6_500, text: "然后我让前端开始联调。")
        let usbRunOn = makeSeg(id: 32, chunkID: 2, startOffsetMS: 1_100, endOffsetMS: 6_600, text: "先把接口文档发出来然后我让前端开始联调")

        let planA = TranscriptMerger.plan(segments: [mac1, mac2, usbRunOn], chunks: [mac, usb])
        XCTAssertEqual(planA.canonicalSegments.map(\.id), [30, 31])
        XCTAssertNotNil(planA.mergedInto[32])

        // Direction B: Mac emitted 1 full sentence, USB split into 2 clauses.
        let macFull = makeSeg(id: 40, chunkID: 1, startOffsetMS: 20_000, endOffsetMS: 26_000, text: "明天上午十点评审新方案，大家提前看一下文档。")
        let usb1 = makeSeg(id: 41, chunkID: 2, startOffsetMS: 20_100, endOffsetMS: 22_800, text: "明天上午十点评审新方案")
        let usb2 = makeSeg(id: 42, chunkID: 2, startOffsetMS: 23_000, endOffsetMS: 26_100, text: "大家提前看一下文档")

        let planB = TranscriptMerger.plan(segments: [macFull, usb1, usb2], chunks: [mac, usb])
        XCTAssertEqual(planB.canonicalSegments.map(\.id), [40])
        XCTAssertEqual(planB.mergedInto, [41: 40, 42: 40])
        XCTAssertNil(planB.canonicalSegments[0].mergedSources)
    }

    func testClockSkewAlignmentWithinTwoSeconds() {
        let mac = makeChunk(id: 1, startOffsetMS: 0, durationMS: 300_000, device: "DJI Mic")
        let usb = makeChunk(id: 2, startOffsetMS: 0, durationMS: 300_000, device: "USB Mic")

        let macSeg = makeSeg(id: 50, chunkID: 1, startOffsetMS: 10_000, endOffsetMS: 11_500, text: "这个预算方案今天必须敲定")
        // USB clock is +1.9s after Mac ends -> non-overlapping in wall clock, within 2.5s skew & 4s start-offset tolerance.
        let usbSeg = makeSeg(id: 51, chunkID: 2, startOffsetMS: 13_400, endOffsetMS: 14_900, text: "这个预算方案今天必须敲定")

        let plan = TranscriptMerger.plan(segments: [macSeg, usbSeg], chunks: [mac, usb])
        XCTAssertEqual(plan.canonicalSegments.map(\.id), [50])
        XCTAssertEqual(plan.mergedInto, [51: 50])
    }

    func testDualTrackStereoPreservesOtherSpeakerWhileFoldingSelfEcho() {
        let macDual = makeChunk(id: 1, startOffsetMS: 0, durationMS: 300_000, device: "DJI Mic")
        let usb = makeChunk(id: 2, startOffsetMS: 0, durationMS: 300_000, device: "USB Mic")

        let macLeftSelf = makeSeg(
            id: 60, chunkID: 1, startOffsetMS: 5_000, endOffsetMS: 8_000,
            text: "我这边已经把线上日志都拉下来了",
            speakerID: "spk_self", speakerLabel: "我", speakerSource: .auto, speakerScore: 0.90
        )
        let macRightOther = makeSeg(
            id: 61, chunkID: 1, startOffsetMS: 5_200, endOffsetMS: 8_500,
            text: "好的那我们看下报错堆栈在哪里",
            speakerLabel: "对方", speakerSource: .auto
        )
        let usbEchoSelf = makeSeg(
            id: 62, chunkID: 2, startOffsetMS: 5_100, endOffsetMS: 7_900,
            text: "我这边已经把线上日志都拉下来了"
        )

        let plan = TranscriptMerger.plan(segments: [macLeftSelf, macRightOther, usbEchoSelf], chunks: [macDual, usb])
        XCTAssertEqual(plan.canonicalSegments.map(\.id), [60, 61])
        XCTAssertEqual(plan.mergedInto, [62: 60])
        XCTAssertNil(plan.canonicalSegments[0].mergedSources)
        XCTAssertNil(plan.canonicalSegments[1].mergedSources)
    }

    func testWalkAwayEmptyDeskPreservesUSBSpeechAndMergesCoveredDuration() {
        // Both Mac and USB recorded the same 5-minute window, but Mac was silent (empty).
        let macSilent = makeChunk(id: 1, startOffsetMS: 0, durationMS: 300_000, device: "DJI Mic")
        let usbHallway = makeChunk(id: 2, startOffsetMS: 0, durationMS: 300_000, device: "USB Mic")
        let usbSeg = makeSeg(id: 70, chunkID: 2, startOffsetMS: 45_000, endOffsetMS: 49_000, text: "刚在茶水间碰见老王，说下周二提前验收。")

        let merged = TranscriptMerger.merge([usbSeg], chunks: [macSilent, usbHallway])
        XCTAssertEqual(merged.map(\.id), [70])
        XCTAssertEqual(TranscriptMerger.mergedDurationMS(of: [macSilent, usbHallway]), 300_000)
    }

    func testPartialOverlapInterleavesHallwayUSBSegmentsChronologically() {
        let mac = makeChunk(id: 1, startOffsetMS: 0, durationMS: 120_000, device: "DJI Mic")
        let usb = makeChunk(id: 2, startOffsetMS: 0, durationMS: 300_000, device: "USB Mic")

        let macSeg1 = makeSeg(id: 80, chunkID: 1, startOffsetMS: 10_000, endOffsetMS: 14_000, text: "我先去楼下拿个快递马上回来。")
        let usbSeg1 = makeSeg(id: 81, chunkID: 2, startOffsetMS: 10_200, endOffsetMS: 14_100, text: "我先去楼下拿个快递马上回来")
        let usbHallway = makeSeg(id: 82, chunkID: 2, startOffsetMS: 150_000, endOffsetMS: 154_000, text: "电梯里遇到测试同学说 Bug 已复现。")

        let plan = TranscriptMerger.plan(segments: [macSeg1, usbSeg1, usbHallway], chunks: [mac, usb])
        XCTAssertEqual(plan.canonicalSegments.map(\.id), [80, 82])
        XCTAssertEqual(plan.mergedInto, [81: 80])
    }

    func testManualLabelOnUSBIsPreservedAndDifferentManualSpeakersNeverMerge() {
        let mac = makeChunk(id: 1, startOffsetMS: 0, durationMS: 300_000, device: "DJI Mic")
        let usb = makeChunk(id: 2, startOffsetMS: 0, durationMS: 300_000, device: "USB Mic")

        let macUnlabelled = makeSeg(id: 90, chunkID: 1, startOffsetMS: 10_000, endOffsetMS: 13_000, text: "这个问题今晚解决")
        let usbManual = makeSeg(
            id: 91, chunkID: 2, startOffsetMS: 10_100, endOffsetMS: 13_000,
            text: "这个问题今晚解决",
            speakerID: "spk_a", speakerLabel: "张三", speakerSource: .manual
        )
        let plan1 = TranscriptMerger.plan(segments: [macUnlabelled, usbManual], chunks: [mac, usb])
        XCTAssertEqual(plan1.canonicalSegments.map(\.id), [91])
        XCTAssertEqual(plan1.mergedInto, [90: 91])

        // Two segments manually tagged as different speakers must NOT merge even with identical text.
        let macManualSelf = makeSeg(
            id: 92, chunkID: 1, startOffsetMS: 30_000, endOffsetMS: 32_000,
            text: "收到没问题",
            speakerID: "spk_self", speakerLabel: "我", speakerSource: .manual
        )
        let usbManualOther = makeSeg(
            id: 93, chunkID: 2, startOffsetMS: 30_100, endOffsetMS: 32_100,
            text: "收到没问题",
            speakerID: "spk_b", speakerLabel: "李四", speakerSource: .manual
        )
        let plan2 = TranscriptMerger.plan(segments: [macManualSelf, usbManualOther], chunks: [mac, usb])
        XCTAssertEqual(plan2.canonicalSegments.map(\.id), [92, 93])
        XCTAssertTrue(plan2.mergedInto.isEmpty)
    }

    func testSequentialSameDeviceChunksDoNotMergeAcrossBoundary() {
        let mac1 = makeChunk(id: 1, startOffsetMS: 0, durationMS: 300_000, device: "DJI Mic")
        let mac2 = makeChunk(id: 2, startOffsetMS: 300_000, durationMS: 300_000, device: "DJI Mic")

        let tail = makeSeg(id: 100, chunkID: 1, startOffsetMS: 299_000, endOffsetMS: 299_800, text: "好的")
        let head = makeSeg(id: 101, chunkID: 2, startOffsetMS: 300_200, endOffsetMS: 301_000, text: "好的")

        let plan = TranscriptMerger.plan(segments: [tail, head], chunks: [mac1, mac2])
        XCTAssertEqual(plan.canonicalSegments.map(\.id), [100, 101])
        XCTAssertTrue(plan.mergedInto.isEmpty)
    }

    func testLocalMeetingOverridesCollidingAmbientAudioWhilePreservingOutsideAmbient() {
        // Local Mac meeting covers [60s, 240s]; USB ambient recording runs [0s, 300s].
        let macMeeting = makeChunk(id: 1, startOffsetMS: 60_000, durationMS: 180_000, device: "MN108(0.0.3) + 系统音频")
        let usbAmbient = makeChunk(id: 2, startOffsetMS: 0, durationMS: 300_000, device: "USB Mic")

        // 1. Pre-meeting hallway talk (outside meeting window) -> preserved.
        let preAmbient = makeSeg(id: 201, chunkID: 2, startOffsetMS: 15_000, endOffsetMS: 20_000, text: "开会前先去茶水间接杯水。")

        // 2. Same utterance during meeting where ambient picked up extra room chatter -> local meeting still wins.
        let meetingSelf = makeSeg(
            id: 202, chunkID: 1, startOffsetMS: 80_000, endOffsetMS: 85_000,
            text: "第一期先打通日报自动化。",
            speakerID: "spk_self", speakerLabel: "我", speakerSource: .auto
        )
        let ambientLongerChallenger = makeSeg(
            id: 203, chunkID: 2, startOffsetMS: 79_800, endOffsetMS: 86_200,
            text: "第一期先打通日报自动化旁边顺便帮我拿份快递。"
        )

        // 3. Remote peer in meeting + colliding unmatched office ambient chatter -> peer kept, ambient suppressed.
        let meetingPeer = makeSeg(
            id: 204, chunkID: 1, startOffsetMS: 120_000, endOffsetMS: 126_000,
            text: "同意，趋势预警放到第二期接本地大模型。",
            speakerLabel: "对方", speakerSource: .auto
        )
        let collidingOfficeNoise = makeSeg(
            id: 205, chunkID: 2, startOffsetMS: 150_000, endOffsetMS: 155_000,
            text: "隔壁工位讨论中午点什么外卖。"
        )

        // 4. Post-meeting ambient talk (outside meeting window) -> preserved.
        let postAmbient = makeSeg(id: 206, chunkID: 2, startOffsetMS: 270_000, endOffsetMS: 275_000, text: "散会了把白板擦干净。")

        let plan = TranscriptMerger.plan(
            segments: [preAmbient, meetingSelf, ambientLongerChallenger, meetingPeer, collidingOfficeNoise, postAmbient],
            chunks: [macMeeting, usbAmbient]
        )

        XCTAssertEqual(plan.canonicalSegments.map(\.id), [201, 202, 204, 206])
        XCTAssertEqual(plan.mergedInto[203], 202)
        XCTAssertEqual(plan.mergedInto[205], 204)
    }

    func testStoreReconcileDayExporterAndPythonSkillEndToEnd() throws {
        let store = try Store(url: StorageLayout.databaseURL)
        let tz = TimeZone(secondsFromGMT: 8 * 3600)!
        let start = ms(hour: 10, minute: 0, day: day)

        var macChunk = ChunkRecord(
            startMS: start, durationMS: 300_000, day: day,
            filePath: scratch.appendingPathComponent("mac.caf").path,
            byteCount: 2048, deviceName: "DJI Mic"
        )
        var usbChunk = ChunkRecord(
            startMS: start, durationMS: 300_000, day: day,
            filePath: scratch.appendingPathComponent("usb.m4a").path,
            byteCount: 1024, deviceName: "USB Mic"
        )
        try store.insertChunk(&macChunk)
        try store.insertChunk(&usbChunk)

        try store.recordTranscript(
            TranscriptRecord(chunkID: macChunk.id, state: .done, engine: "speechTranscriber", finishedMS: 1),
            segments: [
                SegmentRecord(
                    chunkID: macChunk.id, startMS: start + 5_000, endMS: start + 9_000, day: day,
                    text: "今天上线前需要核对数据库迁移脚本。",
                    speakerID: "spk_self", speakerLabel: "我", speakerSource: .auto, speakerScore: 0.91
                ),
            ]
        )
        try store.recordTranscript(
            TranscriptRecord(chunkID: usbChunk.id, state: .done, engine: "speechTranscriber", finishedMS: 2),
            segments: [
                SegmentRecord(
                    chunkID: usbChunk.id, startMS: start + 5_300, endMS: start + 9_100, day: day,
                    text: "今天上线前需要核对数据库迁移脚本"
                ),
                SegmentRecord(
                    chunkID: usbChunk.id, startMS: start + 200_000, endMS: start + 204_000, day: day,
                    text: "走廊遇到运维同学说备份已经完成。"
                ),
            ]
        )

        let plan = try store.reconcileOverlappingSegments(onDay: day)
        XCTAssertEqual(plan.foldedCount, 1)

        // Default queries return the unified deduplicated timeline.
        let visible = try store.segments(onDay: day)
        XCTAssertEqual(visible.count, 2)
        XCTAssertEqual(visible[0].text, "今天上线前需要核对数据库迁移脚本。")
        XCTAssertNil(visible[0].mergedSources)
        XCTAssertEqual(visible[1].text, "走廊遇到运维同学说备份已经完成。")
        XCTAssertNil(visible[1].mergedSources)

        // Raw includeMerged still preserves folded rows in SQLite.
        XCTAssertEqual(try store.segments(onDay: day, includeMerged: true).count, 3)

        // Search, recent, and daySummaries ignore folded rows and deduplicate covered duration.
        XCTAssertEqual(try store.searchSegments(query: "迁移脚本").count, 1)
        XCTAssertEqual(try store.recentSegments(limit: 10).count, 2)
        let summaries = try store.daySummaries()
        XCTAssertEqual(summaries.count, 1)
        XCTAssertEqual(summaries[0].recordedMS, 300_000)
        XCTAssertEqual(summaries[0].sentenceCount, 2)

        // DayExporter writes sources metadata for merged sentences.
        let exportedDay = try XCTUnwrap(DayExporter.syncDay(day, from: store, to: StorageLayout.transcriptsDirectory, nowMS: start + 300_000, timeZone: tz))
        XCTAssertEqual(exportedDay.sentenceCount, 2)
        let handoff = try JSONDecoder().decode(HandoffTranscript.self, from: Data(contentsOf: exportedDay.transcriptJSON))
        XCTAssertNil(handoff.conversations[0].sentences[0].sources)
        XCTAssertNil(handoff.conversations[0].sentences[1].sources)

        // Exported Python reader script excludes folded rows and omits single-source metadata.
        let skillOut = try SkillExporter.export(
            to: scratch.appendingPathComponent("skill/a-ear", isDirectory: true),
            config: .init(dataDirectory: StorageLayout.applicationSupportDirectory)
        )
        let readJSONText = try runPython(skillOut.readerScript, args: ["read", day, "--json"])
        let readObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(readJSONText.utf8)) as? [String: Any])
        let convs = try XCTUnwrap(readObj["conversations"] as? [[String: Any]])
        let sents = try XCTUnwrap(convs[0]["sentences"] as? [[String: Any]])
        XCTAssertEqual(sents.count, 2)
        XCTAssertNil(sents[0]["sources"])
        XCTAssertNil(sents[1]["sources"])

        let searchJSONText = try runPython(skillOut.readerScript, args: ["search", "迁移脚本", "--days", "0", "--json"])
        let searchObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(searchJSONText.utf8)) as? [String: Any])
        XCTAssertEqual(searchObj["count"] as? Int, 1)

        // Replacing the Mac chunk clears dangling mergedIntoID pointers cleanly.
        try store.recordTranscript(
            TranscriptRecord(chunkID: macChunk.id, state: .empty, engine: "speechTranscriber", finishedMS: 3),
            segments: []
        )
        _ = try store.reconcileOverlappingSegments(onDay: day)
        XCTAssertEqual(try store.segments(onDay: day).count, 2)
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
