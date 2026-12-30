import Foundation
import XCTest
@testable import AearCore

final class MarkdownBlockParserTests: XCTestCase {
    func testParsesHeadingsParagraphsListsQuotesTablesAndCodeBlocks() {
        let sample = """
        # 核心结论

        这是第一段，包含 **加粗** 和 `RateLimiter.swift`。

        ## 关键细节
        - [x] 已确认重试次数
        - [ ] 待补压测报告
          - 嵌套子项
        1. 第一步检查
        2. 第二步核对

        > 张三原话：退避时间保持 250ms。

        ---

        | 参数 | 代码值 | 会议约定 |
        | --- | :---: | ---: |
        | maxRetries | 5 | 5 |
        | backoffMS | 250 | 250 |

        ```swift
        public struct RateLimiter {
            static let maxRetries = 5
        }
        ```
        """

        let blocks = MarkdownBlockParser.parse(sample)
        XCTAssertEqual(blocks, [
            .heading(level: 1, text: "核心结论"),
            .paragraph("这是第一段，包含 **加粗** 和 `RateLimiter.swift`。"),
            .heading(level: 2, text: "关键细节"),
            .listItem(orderedIndex: nil, indentLevel: 0, checkbox: true, text: "已确认重试次数"),
            .listItem(orderedIndex: nil, indentLevel: 0, checkbox: false, text: "待补压测报告"),
            .listItem(orderedIndex: nil, indentLevel: 1, checkbox: nil, text: "嵌套子项"),
            .listItem(orderedIndex: 1, indentLevel: 0, checkbox: nil, text: "第一步检查"),
            .listItem(orderedIndex: 2, indentLevel: 0, checkbox: nil, text: "第二步核对"),
            .blockquote("张三原话：退避时间保持 250ms。"),
            .thematicBreak,
            .table(headers: ["参数", "代码值", "会议约定"], rows: [
                ["maxRetries", "5", "5"],
                ["backoffMS", "250", "250"],
            ]),
            .codeBlock(language: "swift", code: "public struct RateLimiter {\n    static let maxRetries = 5\n}", isClosed: true),
        ])
    }

    func testStreamingUnclosedCodeFenceAndInlineBalancing() {
        let streaming = """
        正在给出示例：

        ```python
        def retry():
            return 5
        """
        let blocks = MarkdownBlockParser.parse(streaming)
        XCTAssertEqual(blocks, [
            .paragraph("正在给出示例："),
            .codeBlock(language: "python", code: "def retry():\n    return 5", isClosed: false),
        ])

        XCTAssertEqual(MarkdownBlockParser.balanceStreamingInline("查看 `RateLimiter"), "查看 `RateLimiter`")
        XCTAssertEqual(MarkdownBlockParser.balanceStreamingInline("核心结论：**已确认"), "核心结论：**已确认**")
        XCTAssertEqual(MarkdownBlockParser.balanceStreamingInline("正常 **文本** 和 `代码`"), "正常 **文本** 和 `代码`")
    }

    func testFocusedMeetingInjectedIntoPiAddendum() async throws {
        struct EchoTransport: LLMStreamingTransport {
            func stream(_ request: URLRequest) async throws -> AsyncThrowingStream<String, Error> {
                AsyncThrowingStream { cont in
                    cont.yield("好的")
                    cont.finish()
                }
            }
        }
        let settings = LLMSettings(enabled: true, preset: .ollama, copilotModel: "qwen2.5:7b")
        let engine = MeetingCopilotEngine(workspaceIndexer: WorkspaceIndexer(), store: nil, streamingTransport: EchoTransport())
        await engine.configure(brief: nil, userRoleBrief: "后端", peerLanguageMode: .chinese, settings: settings, apiKey: nil)
        await engine.setFocusedMeeting(.init(
            day: "2026-12-28",
            conversationStartMS: 1_798_000_000_000,
            title: "限流压测评审",
            summary: "确定最大重试 5 次"
        ))
        await engine.sendChatMessage("总结这场会")
        let prompt = await engine.lastBuiltChatSystemPrompt()
        XCTAssertTrue(prompt.contains("day=2026-12-28"))
        XCTAssertTrue(prompt.contains("conversation_start_ms=1798000000000"))
        XCTAssertTrue(prompt.contains("限流压测评审"))
        XCTAssertTrue(prompt.contains("确定最大重试 5 次"))
        XCTAssertTrue(prompt.contains("read_meeting"))
    }
}
