import AearCore
import XCTest

final class TranscriptTurnGrouperTests: XCTestCase {
    private func makeSeg(
        id: Int64,
        startMS: Int64,
        endMS: Int64,
        speakerID: String? = nil,
        speakerLabel: String? = nil,
        text: String
    ) -> SegmentRecord {
        SegmentRecord(
            id: id,
            chunkID: 1,
            startMS: startMS,
            endMS: endMS,
            day: "2026-12-30",
            text: text,
            speakerID: speakerID,
            speakerLabel: speakerLabel
        )
    }

    func testGroupsSameSpeakerMonologueAndAppliesSoftParagraphCap() {
        let segments = [
            makeSeg(id: 1, startMS: 0, endMS: 8_000, speakerLabel: "对方", text: "第一句说明一下整体排期情况。"),
            makeSeg(id: 2, startMS: 11_000, endMS: 22_000, speakerLabel: "对方", text: "第二句补充一下测试资源安排。"),
            makeSeg(id: 3, startMS: 25_000, endMS: 36_000, speakerLabel: "对方", text: "第三句讲一下线上回归方案。"),
            // Exceeds 40s soft paragraph cap from startMS=0 after a terminal period -> starts fresh visual paragraph
            makeSeg(id: 4, startMS: 39_000, endMS: 45_000, speakerLabel: "对方", text: "第四句切一个新段落方便阅读。"),
        ]
        let turns = TranscriptTurnGrouper.groupSegments(segments, maxPauseMS: 6_500, maxTurnDurationMS: 40_000, maxTurnChars: 260)
        XCTAssertEqual(turns.count, 2)
        XCTAssertEqual(turns[0].segments.map(\.id), [1, 2, 3])
        XCTAssertEqual(turns[1].segments.map(\.id), [4])
        XCTAssertTrue(turns[0].joinedDisplayText.contains("第一句说明一下整体排期情况。第二句补充一下测试资源安排。"))
    }

    func testAbsorbsMidMonologueBackchannelsWithoutBreakingSpeakerParagraph() {
        let segments = [
            makeSeg(id: 10, startMS: 10_000, endMS: 18_432, speakerID: "spk_self", speakerLabel: "我",
                    text: "行，好的，那就先这样。我们群里那个啥朱老师让对一下，就是我们那个那个视频那个。"),
            makeSeg(id: 11, startMS: 12_560, endMS: 13_312, speakerLabel: "对方", text: "挺好的。"),
            makeSeg(id: 12, startMS: 17_680, endMS: 18_944, speakerLabel: "对方", text: "没事。"),
            makeSeg(id: 13, startMS: 21_260, endMS: 23_036, speakerID: "spk_self", speakerLabel: "我", text: "那个有看吗？"),
            makeSeg(id: 14, startMS: 24_080, endMS: 25_856, speakerLabel: "对方", text: "我看一下吧。"),
        ]
        let turns = TranscriptTurnGrouper.groupSegments(segments)
        XCTAssertEqual(turns.count, 2)
        XCTAssertEqual(turns[0].segments.map(\.id), [10, 13])
        XCTAssertEqual(turns[0].backchannels.map(\.id), [11, 12])
        XCTAssertTrue(turns[0].joinedDisplayText.hasSuffix("视频那个，那个有看吗？"))
        XCTAssertEqual(turns[1].segments.map(\.id), [14])
    }

    func testPreservesDirectAnswerAfterQuestionMarkInsteadOfSwallowingAsBackchannel() {
        let segments = [
            makeSeg(id: 20, startMS: 1_000, endMS: 5_000, speakerID: "spk_self", speakerLabel: "我", text: "那我们这是L1的，是吗？"),
            makeSeg(id: 21, startMS: 5_600, endMS: 6_400, speakerLabel: "对方", text: "对。"),
            makeSeg(id: 22, startMS: 7_200, endMS: 11_000, speakerID: "spk_self", speakerLabel: "我", text: "那看起来L5是level更高的，是吗？"),
        ]
        let turns = TranscriptTurnGrouper.groupSegments(segments)
        XCTAssertEqual(turns.count, 3)
        XCTAssertEqual(turns[0].segments.map(\.id), [20])
        XCTAssertEqual(turns[1].segments.map(\.id), [21])
        XCTAssertTrue(turns[0].backchannels.isEmpty)
        XCTAssertEqual(turns[2].segments.map(\.id), [22])
    }

    func testCoalescesLiveCopilotTurnsWithInlineDraftTailAndInheritedSpeaker() {
        let t1 = CopilotTurn(id: "u1", startMS: 1_000, endMS: 4_000, role: .peer, text: "现在看排队差不多要10个小时。", isFinal: true, speakerName: "张三")
        let t2 = CopilotTurn(id: "u2", startMS: 5_200, endMS: 7_000, role: .peer, text: "也得晚上9点了。", isFinal: true, speakerName: "张三")
        let draft = CopilotTurn(id: "u3", startMS: 8_100, endMS: 9_200, role: .peer, text: "咱们先看一下920那边", isFinal: false, speakerName: nil)

        let coalesced = TranscriptTurnGrouper.coalesceCopilotTurns([t1, t2, draft])
        XCTAssertEqual(coalesced.count, 1)
        XCTAssertEqual(coalesced[0].speakerName, "张三")
        XCTAssertTrue(coalesced[0].isFinal)
        XCTAssertEqual(coalesced[0].text, "现在看排队差不多要10个小时。也得晚上9点了。")
        XCTAssertEqual(coalesced[0].draftTail, "咱们先看一下920那边")
    }
}
