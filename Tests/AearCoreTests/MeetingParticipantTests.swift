import Foundation
import XCTest
@testable import AearCore

final class MeetingParticipantTests: XCTestCase {
    private func parse(_ texts: [String], titles: [String] = [], call: Bool = false,
                       excluding: Set<String> = []) -> MeetingAXTextParser.ParsedWindowInfo {
        MeetingAXTextParser.parse(appName: call ? "微信" : "会议客户端", isOneOnOneCallApp: call,
                                  windowTitles: titles, axTexts: texts, excludedSelfNames: excluding)
    }

    func testUnlabeledAXTextNeverIdentifiesParticipants() {
        let chat = ["明天开会", "好的收到", "需求文档", "张经理发来消息", "张三", "Alice (Host)", "Bob [Muted]"]
        XCTAssertEqual(parse(chat), .init())
        XCTAssertEqual(parse(chat, call: true), .init())
        XCTAssertEqual(parse(chat + ["参会人：张三、李四\n好的收到", "正在讲话：王五"]),
                       .init(activeSpeaker: "王五", participants: ["王五", "张三", "李四"]))
    }

    func testExplicitRosterPrefixesAndSeparators() {
        for prefix in ["参会人", "参会者", "成员", "Participants", "ATTENDEES"] {
            for colon in ["：", " : "] {
                let line = prefix + colon + "张三、李四, Alice；Bob，王五;alice"
                let expected = MeetingAXTextParser.ParsedWindowInfo(participants: ["张三", "李四", "Alice", "Bob", "王五"])
                XCTAssertEqual(parse([line]), expected)
                XCTAssertEqual(parse([], titles: [line]), expected)
            }
        }
    }

    func testChineseSpeakerLabelsAndRoster() {
        for prefix in ["正在讲话", "正在发言", "当前发言", "主讲人", "发言人"] {
            for separator in ["：", " : "] {
                let result = parse(["参会人：王五、张三", prefix + separator + "本人、张三、李四，王五,赵六",
                                    "参会者: 孙七（我）、李四、周八"])
                XCTAssertNil(result.activeSpeaker)
                XCTAssertEqual(result.participants, ["张三", "李四", "王五", "赵六", "周八"])
            }
        }
        for label in ["正在讲话：张三", "张三正在讲话", "张三 正在讲话", "张三(主持人) 正在发言", "张三正在发言"] {
            XCTAssertEqual(parse([label]), .init(activeSpeaker: "张三", participants: ["张三"]), label)
        }
    }

    func testSimultaneousSpeakersNeverSelectOnePerson() {
        let pair = MeetingAXTextParser.ParsedWindowInfo(participants: ["张三", "李四"])
        XCTAssertEqual(parse(["正在讲话：张三、李四"]), pair)
        XCTAssertEqual(parse(["正在讲话：", "张三、李四"]), pair)
        XCTAssertEqual(parse(["张三正在发言", "发言人：李四"], titles: ["张三 - 微信"], call: true), pair)
        XCTAssertEqual(parse(["Talking: Alice, Bob"]), .init(participants: ["Alice", "Bob"]))
        XCTAssertEqual(parse(["Talking: Alice"], titles: ["ALICE is speaking"]),
                       .init(activeSpeaker: "Alice", participants: ["Alice"]))
    }

    func testSplitSpeakerLabels() {
        for prefix in ["正在讲话：", "正在讲话", "正在发言", "当前发言 :", "主讲人", "发言人："] {
            XCTAssertEqual(parse([prefix, "张三", "明天开会", "好的收到"]),
                           .init(activeSpeaker: "张三", participants: ["张三"]))
        }
        for prefix in ["Talking", "Talking:", "SPEAKING", "Active  Speaker :"] {
            XCTAssertEqual(parse([prefix, "Alice Chen"]), .init(activeSpeaker: "Alice Chen", participants: ["Alice Chen"]))
        }
        XCTAssertEqual(parse(["正在讲话：", "本人、张三、李四"], excluding: ["李四"]),
                       .init(activeSpeaker: "张三", participants: ["张三"]))
    }

    func testSplitLabelOnlyConsumesImmediatelyAdjacentUnlabeledNode() {
        for gap in ["", "  ", "静音", "00:12"] {
            XCTAssertEqual(parse(["正在讲话：", gap, "需求文档", "张经理发来消息"]), .init())
        }
        XCTAssertEqual(parse(["正在讲话：", "参会者：张三、李四"]), .init(participants: ["张三", "李四"]))
        XCTAssertEqual(parse(["Talking:", "Bob is speaking"]), .init(activeSpeaker: "Bob", participants: ["Bob"]))
    }

    func testEnglishLabelsAndWindowConflict() {
        for label in ["Talking: Alice Chen", "SPEAKING : Alice Chen (Host)", "Active Speaker: Alice Chen",
                      "Alice Chen IS TALKING", "Alice Chen is speaking"] {
            let result = parse([label, "alice chen", "Bob [Muted]"], titles: ["Zoom", "Bob is speaking", "Weekly Sync"])
            XCTAssertEqual(result, .init(meetingTitle: "Weekly Sync",
                                         participants: ["Alice Chen", "Bob"]), label)
        }
        XCTAssertEqual(parse([], titles: ["Bob is speaking"]).activeSpeaker, "Bob")
    }

    func testTitleAndNoise() {
        let apps = ["腾讯会议", "飞书", "飞书会议", "Zoom", "Zoom Workplace", "Microsoft Teams", "钉钉",
                    "Google Chrome", "会议客户端"]
        let controls = [
            "静音", "取消静音", "解除静音", "开启视频", "关闭视频", "共享屏幕", "停止共享", "参会者", "成员",
            "聊天", "录制", "正在录制", "举手", "更多", "离开", "离开会议", "结束", "结束会议", "设置", "最小化",
            "最大化", "关闭", "全屏", "语音通话", "视频通话", "通话中", "微信", "企业微信", "Zoom Meeting",
            "Teams", "FaceTime", "Mute", "Unmute", "Start Video", "Stop Video", "Share Screen", "Participants",
            "Chat", "Record", "Recording", "Leave", "End", "Settings", "More", "Reaction", "Reactions",
            "Security", "Notes", "Apps", "Whiteboards", "AI Companion", "我", "本人", "主持人", "Host", "You", "Me"
        ]
        let invalid = ["参会者(5)", "Participants (12)", "00:12", "01:23:45", "1234", "++", "😊😊", "张",
                       "http://example.com", "https://example.com", "alice@work", "abc/def", "abc\\def",
                       "A B C D E", String(repeating: "a", count: 33), String(repeating: "张", count: 13)]
        let entries = apps + controls + invalid + ["产品周会", "张三（主持人）", "Alice (Host)", "Bob [Muted]"]
        let result = parse(entries.map { "参会人：" + $0 },
                           titles: apps + [" 产品周会 ", "其他窗口"])
        XCTAssertEqual(result, .init(meetingTitle: "产品周会", participants: ["张三", "Alice", "Bob"]))
    }

    func testSelfMarkersAndExcludedNames() {
        let result = parse(["正在讲话：张三（我）、Alice (ME),Bob [You],FOUR,李四",
                            "参会者：张三(我，主持人) [Muted]、Four (Host)、Megan (Member)、李四"], excluding: [" four "])
        XCTAssertEqual(result, .init(activeSpeaker: "李四", participants: ["李四", "Megan"]))
    }

    func testCallNamesAndAmbiguity() {
        for title in ["王五 - 微信", "王五 · 语音通话", "王五语音通话", "王五视频通话 - 微信", "王五 - 企业微信"] {
            let result = parse([], titles: ["微信", "语音通话", title, "王五", "FOUR - 微信"], call: true,
                               excluding: ["Four"])
            XCTAssertEqual(result, .init(activeSpeaker: "王五", participants: ["王五"]), title)
        }
        XCTAssertNil(parse([], titles: ["王五", "李四"], call: true).activeSpeaker)
        XCTAssertEqual(parse(["正在讲话：李四"], titles: ["王五"], call: true).activeSpeaker, "李四")
    }

    func testAliasParsingAndBoundaries() {
        let aliases = SelfMentionDetector.parseAliases(" 我,本人、 自己，ME;i；Self\n建明,武建明, Four, four ,李,",
                                                        fallbackSelfSpeakerName: " Alex ")
        XCTAssertEqual(aliases, ["建明", "武建明", "Four", "Alex"])
        XCTAssertEqual(SelfMentionDetector.parseAliases("Four", fallbackSelfSpeakerName: "FOUR"), ["Four"])
        XCTAssertEqual(SelfMentionDetector.parseAliases("", fallbackSelfSpeakerName: "我"), [])
        XCTAssertEqual(SelfMentionDetector.mentionsSelf(in: "请武建明回复", aliases: aliases), "武建明")
        XCTAssertEqual(SelfMentionDetector.mentionsSelf(in: "请fOuR回答", aliases: aliases), "Four")
        XCTAssertEqual(SelfMentionDetector.mentionsSelf(in: "Fourteen, ALEX?", aliases: aliases), "Alex")
        for text in ["Fourteen", "before", "4Four", "Four2", "aFour", "我 Me"] {
            XCTAssertNil(SelfMentionDetector.mentionsSelf(in: text, aliases: aliases + ["我", "Me"]), text)
        }
    }

    func testMentionPriorityAndGuards() {
        var turn = CopilotTurn(startMS: 0, role: .peer, text: "接口支持吗？")
        XCTAssertNil(turn.speakerName)
        XCTAssertNil(turn.speakerOrigin)
        XCTAssertFalse(turn.mentionsMe)
        func trigger() -> CopilotTriggerKind {
            QuestionAndClaimDetector.evaluate(latestTurn: turn, recentTurns: [], nowMS: 100, workspaceHitScore: 4)
        }
        turn.mentionsMe = true
        XCTAssertEqual(trigger(), .mentionedMe)
        turn.role = .me
        XCTAssertEqual(trigger(), .none)
        turn.role = .mixed
        turn.isFinal = false
        XCTAssertEqual(trigger(), .none)
        turn.isFinal = true
        turn.text = "  "
        XCTAssertEqual(trigger(), .none)
    }

    func testSettingsDefaultsAndRoundTrip() throws {
        for json in ["{}", #"{"userNameAliases":1,"autoLearnMeetingVoiceprints":"no"}"#] {
            let settings = try JSONDecoder().decode(AppSettings.self, from: Data(json.utf8))
            XCTAssertEqual(settings.userNameAliases, "")
            XCTAssertTrue(settings.autoLearnMeetingVoiceprints)
        }
        var settings = AppSettings()
        settings.userNameAliases = "建明, Four"
        settings.autoLearnMeetingVoiceprints = false
        let decoded = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(decoded.userNameAliases, settings.userNameAliases)
        XCTAssertFalse(decoded.autoLearnMeetingVoiceprints)

        // Effective aliases fall back to system user name only when user left aliases blank.
        XCTAssertEqual(
            SelfMentionDetector.effectiveAliases("", fallbackSelfSpeakerName: nil, systemFallbacks: ["Four"]),
            ["Four"]
        )
        XCTAssertEqual(
            SelfMentionDetector.effectiveAliases("建明", fallbackSelfSpeakerName: nil, systemFallbacks: ["Four"]),
            ["建明"]
        )
    }

    private actor Mock: LLMStreamingTransport {
        private(set) var count = 0
        func stream(_ request: URLRequest) async throws -> AsyncThrowingStream<String, Error> {
            count += 1
            return AsyncThrowingStream {
                $0.yield("[FOCUS]回复")
                $0.finish()
            }
        }
    }

    func testAliasesAloneDoNotExposeMeetingContext() async throws {
        let engine = MeetingCopilotEngine(workspaceIndexer: WorkspaceIndexer(), store: nil, streamingTransport: Mock())
        await engine.configure(brief: nil, userRoleBrief: "", peerLanguageMode: .chinese,
                               settings: LLMSettings(enabled: true, preset: .ollama), apiKey: nil)
        await engine.updateMeetingContext(title: nil, participants: ["李四"])
        await engine.triggerManualAssist()
        let initial = await engine.lastBuiltPrompts()
        XCTAssertTrue(try XCTUnwrap(initial).user.contains("参会人：李四"))
        await engine.updateMeetingContext(title: " ", participants: [""], userAliases: ["Four"])
        await engine.triggerManualAssist()
        let updated = await engine.lastBuiltPrompts()
        let user = try XCTUnwrap(updated).user
        XCTAssertFalse(user.contains("当前会议："))
        XCTAssertFalse(user.contains("李四"))
        XCTAssertFalse(user.contains("Four"))
    }

    func testDynamicContextAndDelayedMention() async throws {
        let mock = Mock()
        let engine = MeetingCopilotEngine(workspaceIndexer: WorkspaceIndexer(), store: nil, streamingTransport: mock)
        await engine.configure(brief: nil, userRoleBrief: "", peerLanguageMode: .chinese,
                               settings: LLMSettings(enabled: true, preset: .ollama), apiKey: nil)
        await engine.triggerManualAssist()
        let before = await engine.lastBuiltPrompts()
        let baseline = try XCTUnwrap(before)
        let names = (1...17).map { "成员\($0)" }
        await engine.updateMeetingContext(title: "产品\n周会", participants: names,
                                          userAliases: ["建明", "Four", "Alex", "小武", "第五个"])
        var turn = CopilotTurn(startMS: 0, role: .peer, text: "请建明回答")
        await engine.ingestTurn(turn)
        turn.speakerName = " 张三 "
        turn.speakerOrigin = .window
        await engine.ingestTurn(turn)
        turn.speakerName = nil
        turn.mentionsMe = true
        await engine.ingestTurn(turn)
        await engine.ingestTurn(turn)
        let count = await mock.count
        XCTAssertEqual(count, 2)
        let after = await engine.lastBuiltPrompts()
        let prompts = try XCTUnwrap(after)
        XCTAssertEqual(Array(baseline.system.utf8), Array(prompts.system.utf8))
        XCTAssertTrue(prompts.user.contains("当前会议：产品 周会 | 参会人：\(names.prefix(16).joined(separator: "、")) | 我的称呼：建明/Four/Alex/小武\n"))
        XCTAssertTrue(prompts.user.contains("[张三(peer)][点名我] 请建明回答"))
        XCTAssertTrue(prompts.user.contains("触发：mentionedMe"))
        await engine.resetSession()
        await engine.ingestTurn(.init(startMS: 1, role: .mixed, text: "Four", speakerName: " ", mentionsMe: true))
        let reset = await engine.lastBuiltPrompts()
        XCTAssertFalse(try XCTUnwrap(reset).user.contains("当前会议："))
        XCTAssertTrue(try XCTUnwrap(reset).user.contains("[mixed][点名我] Four"))
    }
}
