import Foundation
import XCTest
@testable import AearCore

final class CloudDocsAndMeetingPrepTests: XCTestCase {
    private actor MockHTTPTransport: LLMHTTPTransport {
        var requests: [URLRequest] = []
        let handler: @Sendable (URLRequest) throws -> (Int, [String: String], Data)

        init(handler: @escaping @Sendable (URLRequest) throws -> (Int, [String: String], Data)) {
            self.handler = handler
        }

        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            requests.append(request)
            let (status, headers, data) = try handler(request)
            let resp = HTTPURLResponse(
                url: request.url!,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: headers
            )!
            return (data, resp)
        }
    }

    private struct MockCLIRunner: CLICommandRunning {
        let handler: @Sendable (String, [String]) -> (Int32, String, String)

        func run(
            executable: String,
            arguments: [String],
            timeoutSeconds: TimeInterval
        ) async throws -> (exitCode: Int32, stdout: String, stderr: String) {
            handler(executable, arguments)
        }
    }

    // MARK: - 1. URL & Meeting Invite Parsing

    func testCloudDocURLAndMeetingInviteParsing() {
        let invite = """
        武建明 邀请您参加腾讯会议
        会议主题：AgenticData 零机平台发版与超时参数评审
        会议时间：2026/12/31 15:00-16:00
        参会人：王总、Alice、李工
        点击链接入会，或添加至会议列表：https://meeting.tencent.com/dm/abc12345
        相关文档：
        - 飞书 PRD：https://demo.feishu.cn/wiki/wikcnAlpha12345?from=im
        - 飞书技术方案：https://company.larksuite.com/docx/doxcnBeta67890#heading1
        - 飞书排期表：https://demo.feishu.cn/sheets/shtcnGamma111
        - 腾讯需求文档：https://docs.qq.com/doc/DQUFBQkJCQ0ND
        - 腾讯数据表：https://docs.qq.com/sheet/BB08J213456
        议程：确认超时切块宽限参数与容器扫描卡点
        """
        let parsed = MeetingInviteParser.parse(invite)
        XCTAssertEqual(parsed.title, "AgenticData 零机平台发版与超时参数评审")
        XCTAssertEqual(parsed.timeText, "2026/12/31 15:00-16:00")
        XCTAssertEqual(parsed.attendees, ["王总", "Alice", "李工"])
        XCTAssertEqual(parsed.docLinks.count, 5)
        XCTAssertEqual(parsed.docLinks[0], .init(
            platform: .feishu, kind: .wiki, tokenOrID: "wikcnAlpha12345",
            rawURL: "https://demo.feishu.cn/wiki/wikcnAlpha12345?from=im"
        ))
        XCTAssertEqual(parsed.docLinks[1].platform, .feishu)
        XCTAssertEqual(parsed.docLinks[1].kind, .document)
        XCTAssertEqual(parsed.docLinks[1].tokenOrID, "doxcnBeta67890")
        XCTAssertEqual(parsed.docLinks[2].kind, .spreadsheet)
        XCTAssertEqual(parsed.docLinks[3].platform, .tencentDocs)
        XCTAssertEqual(parsed.docLinks[3].kind, .document)
        XCTAssertEqual(parsed.docLinks[3].tokenOrID, "DQUFBQkJCQ0ND")
        XCTAssertEqual(parsed.docLinks[4].platform, .tencentDocs)
        XCTAssertEqual(parsed.docLinks[4].kind, .spreadsheet)
        XCTAssertEqual(parsed.docLinks[4].tokenOrID, "BB08J213456")
    }

    // MARK: - 2. Feishu CLI Bridge + Native OpenAPI + Incremental Skip

    func testFeishuLocalCLIBridgeAndSyncCache() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("earpiece-feishu-cli-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = try Store(url: root.appendingPathComponent("test.sqlite3"))
        let cli = MockCLIRunner { _, args in
            if args == ["auth", "status"] {
                let json = #"{"appId":"cli_test","identities":{"user":{"available":true,"userName":"武建明"}}}"#
                return (0, json, "")
            }
            if args.first == "docs" && args.contains("+fetch") {
                return (0, "# 发版方案\n\n核心参数：graceSeconds = 6 秒。", "")
            }
            if args.first == "wiki" && args.contains("+space-list") {
                return (0, #"{"data":{"items":[{"space_id":"spc_1","name":"产品研发库"}]}}"#, "")
            }
            return (1, "", "unexpected args: \(args)")
        }
        let feishu = FeishuDocsClient(cliRunner: cli, cliPathResolver: { "/opt/homebrew/bin/lark-cli" })
        let status = await feishu.probeLarkCLI(forceRefresh: true)
        XCTAssertTrue(status.available)
        XCTAssertEqual(status.userName, "武建明")

        let syncManager = CloudDocsSyncManager(
            store: store,
            rootDirectory: root.appendingPathComponent("CloudDocs", isDirectory: true),
            feishu: feishu
        )
        let link = try XCTUnwrap(CloudDocURLParser.parse(urlString: "https://demo.feishu.cn/docx/doxcnTest123"))
        let record = try await syncManager.pullLink(link)
        XCTAssertEqual(record.platform, .feishu)
        XCTAssertEqual(record.title, "发版方案")
        let cachedURL = await syncManager.cachedFileURL(for: record)
        let saved = try String(contentsOf: cachedURL, encoding: .utf8)
        XCTAssertTrue(saved.contains("graceSeconds = 6"))
        XCTAssertEqual(CloudDocsSyncManager.extractSourceURL(fromCachedFile: cachedURL)?.absoluteString, "https://demo.feishu.cn/docx/doxcnTest123")

        let spaces = try await feishu.listWikiSpaces(config: CloudDocsConfiguration())
        XCTAssertEqual(spaces.map(\.name), ["产品研发库"])
    }

    func testFeishuNativeOpenAPIWikiResolveBlocksAndIncrementalSkip() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("earpiece-feishu-api-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = try Store(url: root.appendingPathComponent("test.sqlite3"))
        var cfg = CloudDocsConfiguration(preferLocalLarkCLI: false, feishuAppID: "cli_app")
        let sub = CloudDocSubscription(platform: .feishu, kind: .wikiSpace, targetIDOrURL: "spc_99", title: "技术Wiki")
        cfg.subscriptions = [sub]
        try store.saveCloudDocsConfiguration(cfg)

        let transport = MockHTTPTransport { req in
            let path = req.url?.path ?? ""
            let query = req.url?.query ?? ""
            if path == "/open-apis/wiki/v2/spaces/spc_99/nodes" {
                let json = #"{"code":0,"data":{"has_more":false,"items":[{"node_token":"wikcnNode1","obj_token":"doxcnObj1","obj_type":"docx","title":"架构评审","obj_edit_time":"1700000001"}]}}"#
                return (200, [:], Data(json.utf8))
            }
            if path == "/open-apis/wiki/v2/spaces/get_node" && query.contains("wikcnNode1") {
                let json = #"{"code":0,"data":{"node":{"obj_token":"doxcnObj1","obj_type":"docx","title":"架构评审","obj_edit_time":"1700000001"}}}"#
                return (200, [:], Data(json.utf8))
            }
            if path == "/open-apis/docx/v1/documents/doxcnObj1/blocks" {
                let json = """
                {"code":0,"data":{"has_more":false,"items":[
                  {"block_type":1,"page":{"elements":[{"text_run":{"content":"架构评审"}}]}},
                  {"block_type":4,"heading2":{"elements":[{"text_run":{"content":"核心指标"}}]}},
                  {"block_type":12,"bullet":{"elements":[{"text_run":{"content":"SLA 延迟必须低于 50ms"}}]}}
                ]}}
                """
                return (200, [:], Data(json.utf8))
            }
            return (404, [:], Data("not found \(path)".utf8))
        }

        let tokenJSON = String(
            decoding: try JSONEncoder().encode(FeishuOAuthToken(accessToken: "u_token_ok", expiresAtMS: DayTime.nowMS() + 3_600_000)),
            as: UTF8.self
        )
        let feishu = FeishuDocsClient(
            httpTransport: transport,
            cliPathResolver: { nil },
            loadSecret: { account in
                account == CloudDocsConfiguration.feishuOAuthTokenKeychainAccount ? tokenJSON : nil
            }
        )
        let syncManager = CloudDocsSyncManager(
            store: store,
            rootDirectory: root.appendingPathComponent("CloudDocs", isDirectory: true),
            feishu: feishu
        )

        let firstCount = try await syncManager.syncSubscription(id: sub.id)
        XCTAssertEqual(firstCount, 1)
        let reqsAfterFirst = await transport.requests.count
        XCTAssertEqual(reqsAfterFirst, 3) // nodes + get_node + blocks

        // Second sync with unchanged obj_edit_time should skip fetching document blocks!
        let secondCount = try await syncManager.syncSubscription(id: sub.id)
        XCTAssertEqual(secondCount, 1)
        let reqsAfterSecond = await transport.requests.count
        XCTAssertEqual(reqsAfterSecond, 4) // only 1 extra nodes list call; blocks skipped!

        let records = await syncManager.allCachedRecords()
        XCTAssertEqual(records.count, 1)
        let content = try String(contentsOf: await syncManager.cachedFileURL(for: records[0]), encoding: .utf8)
        XCTAssertTrue(content.contains("## 核心指标"))
        XCTAssertTrue(content.contains("- SLA 延迟必须低于 50ms"))
    }

    // MARK: - 3. Tencent Docs MCP Client (JSON + SSE + 401/400006 Errors)

    func testTencentDocsMCPClientJSONSSEAndAuthErrors() async throws {
        let transport = MockHTTPTransport { req in
            XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer tencent_secret_tok")
            let body = try JSONSerialization.jsonObject(with: XCTUnwrap(req.httpBody)) as? [String: Any]
            let method = body?["method"] as? String ?? ""
            let params = body?["params"] as? [String: Any] ?? [:]

            if method == "initialize" {
                let json = #"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2024-11-05","capabilities":{}}}"#
                return (200, ["Mcp-Session-Id": "sess-qq-1"], Data(json.utf8))
            }
            if method == "tools/list" {
                XCTAssertEqual(req.value(forHTTPHeaderField: "Mcp-Session-Id"), "sess-qq-1")
                let json = #"{"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"get_content"},{"name":"search_space_file"},{"name":"query_space_node"}]}}"#
                return (200, [:], Data(json.utf8))
            }
            if method == "tools/call", (params["name"] as? String) == "get_content" {
                // Simulate Streamable HTTP SSE response!
                let sse = """
                event: message
                data: {"jsonrpc":"2.0","id":3,"result":{"content":[{"type":"text","text":"{\\"title\\":\\"Q4 预算核对\\",\\"content\\":\\"预算上限为 120 万，负责模块为 BudgetGuard。\\"}"}]}}

                """
                return (200, ["Content-Type": "text/event-stream"], Data(sse.utf8))
            }
            if method == "tools/call", (params["name"] as? String) == "query_space_node" {
                let json = #"{"jsonrpc":"2.0","id":4,"result":{"content":[{"type":"text","text":"{\"items\":[{\"file_id\":\"D123\",\"title\":\"评审清单\",\"type\":\"doc\"},{\"file_id\":\"F99\",\"title\":\"项目资料\",\"type\":\"folder\"}]}"}]}}"#
                return (200, [:], Data(json.utf8))
            }
            return (400, [:], Data("bad".utf8))
        }

        let client = TencentDocsMCPClient(
            httpTransport: transport,
            loadSecret: { _ in "Bearer tencent_secret_tok" }
        )
        let tools = try await client.testConnection()
        XCTAssertEqual(tools, ["get_content", "search_space_file", "query_space_node"])

        let doc = try await client.fetchDocument(fileID: "D123")
        XCTAssertEqual(doc.title, "Q4 预算核对")
        XCTAssertTrue(doc.markdown.contains("BudgetGuard"))

        let nodes = try await client.listSpaceNodes()
        XCTAssertEqual(nodes.count, 2)
        XCTAssertEqual(nodes[1].isFolder, true)

        // Verify 401 unauthorized maps cleanly to missingCredentials
        let unauth = TencentDocsMCPClient(
            httpTransport: MockHTTPTransport { _ in (401, [:], Data(#"{"error":"invalid_token"}"#.utf8)) },
            loadSecret: { _ in "expired" }
        )
        do {
            _ = try await unauth.testConnection()
            XCTFail("Expected 401 error")
        } catch let err as CloudDocsError {
            if case .missingCredentials(let msg) = err {
                XCTAssertTrue(msg.contains("401"))
            } else {
                XCTFail("Unexpected error: \(err)")
            }
        }
    }

    // MARK: - 4. Two-Hop Meeting Prep + Synonym Expansion Hits English Code From Chinese Speech

    func testMeetingPrepTwoHopAndOralSynonymRetrieval() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("earpiece-prep-\(UUID().uuidString)")
        let repoDir = root.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try """
        public struct ChunkCutPolicy {
            public static let graceSeconds: Int = 6
        }
        """.write(to: repoDir.appendingPathComponent("ChunkCutPolicy.swift"), atomically: true, encoding: .utf8)

        let store = try Store(url: root.appendingPathComponent("test.sqlite3"))
        let cli = MockCLIRunner { _, args in
            if args == ["auth", "status"] {
                return (0, #"{"identities":{"user":{"available":true,"userName":"Four"}}}"#, "")
            }
            return (0, "# 超时切块设计\n\n实现在 ChunkCutPolicy 的 graceSeconds，当前配置 6 秒。", "")
        }
        let cloudDocs = CloudDocsSyncManager(
            store: store,
            rootDirectory: root.appendingPathComponent("CloudDocs", isDirectory: true),
            feishu: FeishuDocsClient(cliRunner: cli, cliPathResolver: { "/opt/homebrew/bin/lark-cli" })
        )

        let indexer = WorkspaceIndexer()
        var profile = CopilotWorkspaceProfile(name: "A-ear", folderPaths: [repoDir.path])
        _ = indexer.index(profile: profile)

        let prepLLM = MockHTTPTransport { _ in
            let payload: [String: Any] = [
                "choices": [[
                    "message": [
                        "content": """
                        {
                          "cheatSheet": "### 代码与配置锚点\\n- `ChunkCutPolicy.swift:2`：`graceSeconds = 6` 秒。",
                          "glossary": ["ChunkCutPolicy", "graceSeconds"],
                          "synonyms": {"超时切块": ["ChunkCutPolicy", "graceSeconds"]}
                        }
                        """,
                    ],
                ]],
            ]
            return (200, [:], try JSONSerialization.data(withJSONObject: payload))
        }

        let outcome = await MeetingPrepService.prepare(
            inviteText: "会议主题：超时切块评审\n文档：https://demo.feishu.cn/docx/doxcnPrep1",
            profile: profile,
            workspaceIndexer: indexer,
            store: store,
            cloudDocs: cloudDocs,
            settings: LLMSettings(
                enabled: true,
                preset: .ollama,
                model: "mock",
                temperatureOverride: 0.35,
                summaryMaxTokensOverride: 6000,
                lightMaxTokensOverride: 700,
                extraBodyJSON: #"{"reasoning_effort":"none"}"#,
                extraHeadersJSON: #"{"X-Prep-Tag":"pre-meeting"}"#
            ),
            apiKey: nil,
            transport: prepLLM
        )
        let prepRequests = await prepLLM.requests
        let prepReq = try XCTUnwrap(prepRequests.first)
        XCTAssertEqual(prepReq.value(forHTTPHeaderField: "X-Prep-Tag"), "pre-meeting")
        let prepBody = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(prepReq.httpBody)) as? [String: Any])
        XCTAssertEqual(prepBody["max_tokens"] as? Int, 6000)
        XCTAssertEqual(try XCTUnwrap(prepBody["temperature"] as? Double), 0.35, accuracy: 0.0001)
        XCTAssertEqual(prepBody["reasoning_effort"] as? String, "none")
        XCTAssertEqual(outcome.pulledDocs.count, 1)
        XCTAssertTrue(outcome.cheatSheetMarkdown.contains("graceSeconds = 6"))
        XCTAssertEqual(outcome.oralToCodeSynonyms["超时切块"], ["ChunkCutPolicy", "graceSeconds"])

        // Apply prepared pack to profile -> index -> ask pure Chinese oral question in live fast mode!
        profile.preparedCheatSheet = outcome.cheatSheetMarkdown
        profile.preparedGlossary = outcome.glossaryTerms
        profile.preparedSynonyms = outcome.oralToCodeSynonyms
        let cloudRoots = await cloudDocs.activeCacheRoots()
        let brief = indexer.index(profile: profile, extraFolderPaths: cloudRoots)

        actor FastCaptureTransport: LLMStreamingTransport {
            var requests: [URLRequest] = []
            func stream(_ request: URLRequest) async throws -> AsyncThrowingStream<String, Error> {
                requests.append(request)
                return AsyncThrowingStream { sink in
                    sink.yield("<think>internal reasoning should be stripped</think>[REPLY_A]确认 | 目前 ChunkCutPolicy 配的是 6 秒[EVIDENCE]ChunkCutPolicy.swift:2 为 6 秒[FOCUS]超时切块")
                    sink.finish()
                }
            }
        }
        let fastTransport = FastCaptureTransport()
        let engine = MeetingCopilotEngine(workspaceIndexer: indexer, store: store, cloudDocs: cloudDocs, streamingTransport: fastTransport)
        await engine.configure(
            brief: brief,
            userRoleBrief: "负责人",
            peerLanguageMode: .chinese,
            settings: LLMSettings(enabled: true, preset: .ollama, copilotModel: "fast"),
            apiKey: nil
        )
        await engine.ingestTurn(.init(startMS: DayTime.nowMS(), role: .peer, text: "超时切块改成30秒了吗？"))

        let requests = await fastTransport.requests
        XCTAssertEqual(requests.count, 1) // 0 tool rounds -> single fast pass!
        let reqBody = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(requests[0].httpBody)) as? [String: Any])
        XCTAssertNil(reqBody["tools"]) // Fast live path sends NO tools!
        let rawPrompts = await engine.lastBuiltPrompts()
        let prompts = try XCTUnwrap(rawPrompts)
        XCTAssertTrue(prompts.system.contains("graceSeconds = 6"))
        XCTAssertTrue(prompts.user.contains("ChunkCutPolicy.swift")) // Chinese oral query hit English Swift file via synonym expansion!

        let snapshot = await engine.currentSnapshot()
        XCTAssertEqual(snapshot.replies.first?.primaryText, "目前 ChunkCutPolicy 配的是 6 秒")
        XCTAssertEqual(snapshot.focus, "超时切块")
        XCTAssertFalse(snapshot.focus.contains("internal reasoning"))
    }

    // MARK: - 5. Trailing Filler Anti-Preemption & Thinking Control Fallback

    func testTrailingFillerDoesNotCancelActiveAutoStream() async throws {
        actor HoldFirstTransport: LLMStreamingTransport {
            var count = 0
            var cancelled = false
            private var cont: AsyncThrowingStream<String, Error>.Continuation?

            func stream(_ request: URLRequest) async throws -> AsyncThrowingStream<String, Error> {
                count += 1
                let isFirst = (count == 1)
                return AsyncThrowingStream { continuation in
                    if isFirst {
                        self.cont = continuation
                        continuation.onTermination = { term in
                            if case .cancelled = term { Task { await self.markCancelled() } }
                        }
                        continuation.yield("[REPLY_A]确认 | 已支持")
                    } else {
                        continuation.yield("[REPLY_A]新答 | 新话题")
                        continuation.finish()
                    }
                }
            }

            func markCancelled() { cancelled = true }
            func finishFirst() { cont?.finish() }
        }

        let transport = HoldFirstTransport()
        let engine = MeetingCopilotEngine(workspaceIndexer: WorkspaceIndexer(), store: nil, streamingTransport: transport)
        await engine.configure(
            brief: nil,
            userRoleBrief: "",
            peerLanguageMode: .chinese,
            settings: LLMSettings(enabled: true, preset: .ollama, copilotModel: "fast"),
            apiKey: nil
        )

        let first = Task { await engine.ingestTurn(.init(startMS: 10_000, role: .peer, text: "这套并发能扛住吗？")) }
        for _ in 0..<100 {
            if await engine.currentSnapshot().replies.first?.primaryText == "已支持" { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        // Short trailing filler within 4.5s must NOT cancel the active stream!
        await engine.ingestTurn(.init(startMS: 11_500, role: .peer, text: "你看呢？"))
        await engine.ingestTurn(.init(startMS: 12_000, role: .peer, text: "对吧？"))
        let reqCount = await transport.count
        let wasCancelled = await transport.cancelled
        XCTAssertEqual(reqCount, 1)
        XCTAssertFalse(wasCancelled)

        await transport.finishFirst()
        await first.value
    }

    func testDisableThinkingHTTP400FallbackAndSlowModelDetection() async throws {
        XCTAssertTrue(LLMSettings.isLikelySlowReasoningModel("deepseek-reasoner"))
        XCTAssertTrue(LLMSettings.isLikelySlowReasoningModel("deepseek/deepseek-r1"))
        XCTAssertTrue(LLMSettings.isLikelySlowReasoningModel("o3-mini"))
        XCTAssertFalse(LLMSettings.isLikelySlowReasoningModel("deepseek-chat"))
        XCTAssertFalse(LLMSettings.isLikelySlowReasoningModel("qwen-turbo"))

        actor RejectThinkingTransport: LLMStreamingTransport {
            var bodies: [[String: Any]] = []
            func stream(_ request: URLRequest) async throws -> AsyncThrowingStream<String, Error> {
                throw URLError(.unsupportedURL)
            }
            func streamEvents(_ request: URLRequest) async throws -> AsyncThrowingStream<LLMStreamEvent, Error> {
                let obj = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]) ?? [:]
                bodies.append(obj)
                if obj["enable_thinking"] != nil {
                    throw LLMError.httpError(400, "Unknown parameter: enable_thinking")
                }
                return AsyncThrowingStream { sink in
                    sink.yield(.textDelta("OK"))
                    sink.yield(.finish(reason: "stop"))
                    sink.finish()
                }
            }
        }

        let transport = RejectThinkingTransport()
        let qwen = LLMSettings(enabled: true, preset: .qwen, copilotModel: "qwen-turbo")
        let turn = try await LLMClient.streamAgentTurn(
            settings: qwen,
            apiKey: "sk-test",
            messages: [.user("hi")],
            disableThinking: true,
            streamingTransport: transport
        )
        XCTAssertEqual(turn.content, "OK")
        let bodies = await transport.bodies
        XCTAssertEqual(bodies.count, 2)
        XCTAssertEqual(bodies[0]["enable_thinking"] as? Bool, false)
        XCTAssertNil(bodies[1]["enable_thinking"])
    }
}
