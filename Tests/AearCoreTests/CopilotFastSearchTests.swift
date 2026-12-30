import XCTest
#if canImport(AppKit)
import AppKit
import CoreText
#endif
@testable import AearCore

final class CopilotFastSearchTests: XCTestCase {
    private let temp = URL(fileURLWithPath: "/tmp/earpiece-search-\(UUID().uuidString)", isDirectory: true)
    private var root: URL { temp.appendingPathComponent("workspace") }
    private var profile: CopilotWorkspaceProfile {
        CopilotWorkspaceProfile(name: "检索验证", folderPaths: [root.path], sessionGoal: "核对离线方案")
    }

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: temp.path) { try FileManager.default.removeItem(at: temp) }
    }

    @discardableResult
    private func write(_ name: String, _ text: String) throws -> URL {
        let url = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    func testMixedTokens() {
        let query = FastSearchTokenizer.tokenizeQuery("嗯，the HTTPServer_readOnly 离线只读吗？")
        XCTAssertEqual(query.bigrams, ["离线", "线只", "只读"])
        XCTAssertEqual(query.exactSymbols, ["httpserver_readonly"])
        XCTAssertTrue(Set(["http", "server", "read", "only", "u:线"]).isSubset(of: query.terms))
        XCTAssertFalse(query.terms.contains("u:吗"))
        XCTAssertTrue(FastSearchTokenizer.tokenizeQuery("嗯，请问一下这个怎么").terms.isEmpty)
        XCTAssertTrue(FastSearchTokenizer.tokenizeQuery("在线").bigrams.contains("在线"))
        let indexed = FastSearchTokenizer.tokenizeForIndex("read readOnly read x the")
        XCTAssertEqual(indexed.termFrequencies["read"], 3)
        XCTAssertEqual(indexed.length, 5)
    }

    func testSymbolAndMarkdownRankingAndWindows() throws {
        let source = try write("Sources/Mode.swift", "import Foundation\npublic func applyReadOnly() {\n    persist()\n}\nfunc reset() {}")
        try write("plan.md", "# 部署\n## 权限\n### 降级\n断网后进入离线只读模式\n## 备份\n定时归档")
        try write("notes.md", "apply read only 其他记录\n离线同步")
        let indexer = WorkspaceIndexer()
        let brief = indexer.index(profile: profile, userRoleBrief: "开发者", maxBriefChars: 160)
        XCTAssertTrue(brief.glossaryTerms.contains("Mode"))
        XCTAssertFalse(brief.glossaryTerms.contains("applyReadOnly"))
        XCTAssertEqual(brief.indexedChunkCount, 0)
        XCTAssertFalse(brief.promptContext.contains("开发者"))
        XCTAssertLessThanOrEqual(brief.promptContext.count, 160)
        XCTAssertEqual(indexer.currentBrief(), brief)
        let code = try XCTUnwrap(indexer.search(query: "这个 applyReadOnly 是怎么实现的呢？").first)
        XCTAssertEqual(code.citation, "Sources/Mode.swift:2-4")
        XCTAssertTrue(code.chunk.symbols.contains("applyreadonly"))
        let plan = try XCTUnwrap(indexer.search(query: "呃，断网以后可以离线只读吗？").first)
        XCTAssertEqual(plan.chunk.headingOrSymbol, "部署 › 权限 › 降级")
        XCTAssertEqual(plan.citation, "plan.md:3-4")
        XCTAssertEqual(indexer.readFileWindow(absolutePath: source.path, aroundLine: 3, radius: 0), "    persist()")
        XCTAssertTrue(indexer.search(query: "the 嗯").isEmpty)
        XCTAssertTrue(indexer.search(query: "断网", limit: 0).isEmpty)
        indexer.clear()
        XCTAssertNil(indexer.currentBrief())
        XCTAssertNil(indexer.readFileWindow(absolutePath: source.path, aroundLine: 1))
        XCTAssertTrue(indexer.search(query: "applyReadOnly").isEmpty)
    }

    func testBriefOnlyIncludesStructureOverviewAndPinnedHistory() throws {
        try write("Sources/Mode.swift", "func privateOperation() { uploadInternalPayload() }")
        try write("docs/plan.md", "# 离线计划\n## 灰度阶段\nhiddenParagraph\n~~~~sh\n~~~\n# hiddenCommand\n~~~~")
        try write("notes.txt", "# hiddenNotes")
        try write("config.json", "{\"token\":\"hiddenConfig\"}")
        try write("README.md", "# 项目\n简短项目介绍\nhiddenDetail")
        let indexer = WorkspaceIndexer()
        var workspace = profile
        workspace.pinnedMeetingKeys = ["2026-12-01#100"]
        let hits = [200, 100].map { start in
            HistoricalMeetingHit(id: "2026-12-01|\(start)", day: "2026-12-01",
                                 conversationStartMS: Int64(start), timeMS: Int64(start), title: "会议",
                                 snippet: "history\(start)", score: 1, citation: "会议")
        }
        let context = indexer.index(profile: workspace, historicalHits: hits).promptContext
        for expected in ["Sources/", "docs/", "简短项目介绍", "history100", workspace.sessionGoal] {
            XCTAssertTrue(context.contains(expected), expected)
        }
        for omitted in ["离线计划", "privateOperation", "uploadInternalPayload", "hiddenParagraph", "hiddenCommand",
                        "hiddenNotes", "hiddenConfig", "hiddenDetail", "history200"] {
            XCTAssertFalse(context.contains(omitted), omitted)
        }
        XCTAssertTrue(try XCTUnwrap(indexer.search(query: "uploadInternalPayload").first)
            .chunk.snippet.contains("uploadInternalPayload"))
        workspace.pinnedMeetingKeys = []
        XCTAssertFalse(indexer.index(profile: workspace, historicalHits: hits).promptContext.contains("history100"))
    }

    func testCodeWindowsAndSameSizeChanges() throws {
        let lines = (0..<140).map { "func item\($0)() {}" }
        try write("long.swift", lines.joined(separator: "\n"))
        let sql = try write("schema.sql", "CREATE TABLE IF NOT EXISTS accounts (id INTEGER)")
        let indexer = WorkspaceIndexer()
        let workspace = profile
        let first = indexer.index(profile: workspace)
        XCTAssertLessThanOrEqual(first.promptContext.count, 2800)
        let windows = indexer.search(query: "func", limit: 100).map(\.chunk).sorted { $0.startLine < $1.startLine }
        XCTAssertFalse(windows.isEmpty)
        XCTAssertTrue(windows.allSatisfy { (25...65).contains($0.endLine - $0.startLine + 1) })
        XCTAssertEqual(windows.map(\.snippet).joined(separator: "\n"), lines.joined(separator: "\n"))
        XCTAssertEqual(indexer.search(query: "accounts").first?.chunk.headingOrSymbol, "accounts")
        try write("schema.sql", "CREATE TABLE IF NOT EXISTS products (id INTEGER)")
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: sql.path)
        XCTAssertTrue(indexer.search(query: "accounts").isEmpty)
        XCTAssertEqual(indexer.search(query: "products").first?.chunk.headingOrSymbol, "products")
    }

    #if canImport(AppKit) && canImport(PDFKit)
    func testDocumentFormats() throws {
        try write("web.html", "<h1>WebEvidence</h1>")
        for (ext, type) in [("rtf", NSAttributedString.DocumentType.rtf), ("docx", .officeOpenXML)] {
            let string = NSAttributedString(string: "\(ext)Evidence")
            let data = try string.data(from: NSRange(location: 0, length: string.length),
                                       documentAttributes: [.documentType: type])
            try data.write(to: root.appendingPathComponent("file.\(ext)"))
        }
        let url = root.appendingPathComponent("paper.pdf")
        var rect = CGRect(x: 0, y: 0, width: 400, height: 200)
        let context = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &rect, nil))
        context.beginPDFPage(nil)
        context.textPosition = CGPoint(x: 20, y: 80)
        CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: "PdfEvidence")), context)
        context.endPDFPage()
        context.closePDF()

        let indexer = WorkspaceIndexer()
        XCTAssertEqual(indexer.index(profile: profile).indexedFileCount, 4)
        for (term, path) in [("WebEvidence", "web.html"), ("rtfEvidence", "file.rtf"),
                             ("docxEvidence", "file.docx"), ("PdfEvidence", "paper.pdf")] {
            XCTAssertEqual(indexer.search(query: term).first?.chunk.relativePath, path)
        }
    }
    #endif

    func testBoundariesAndSecrets() throws {
        let marker = "ForbiddenMarker"
        let names = [".env", ".envlocal.swift", ".env.local.json", "a.pem", "b.key", "a.p12", "a.pfx", "credentials.json",
                     "secrets.json", "secrets.yaml", "secrets.yml", ".netrc", "id_rsa", "id_ed25519"]
        let directories = [".env-private", ".git", ".hg", ".svn", ".build", "build", "DerivedData", "dist", "node_modules",
                           "venv", ".venv", "__pycache__", "Pods", "vendor", ".next", "target"]
        var denied = try (names + directories.map { "\($0)/content.md" }).map { try write($0, marker).path }
        denied.append(try write("large.txt", marker + String(repeating: "a", count: 1_572_864)).path)
        let outside = try write("../workspace-copy/out.md", marker)
        let alias = root.appendingPathComponent("link.md")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: outside)
        denied += [outside.path, alias.path, root.path + "/../workspace-copy/out.md"]
        try write("ok.md", "safe")
        let indexer = WorkspaceIndexer()
        let brief = indexer.index(profile: profile)
        XCTAssertEqual(brief.indexedFileCount, 1)
        XCTAssertFalse(brief.promptContext.contains(marker))
        XCTAssertTrue(indexer.search(query: marker).isEmpty)
        XCTAssertTrue(try indexer.grepFiles(pattern: marker).get().citations.isEmpty)
        for path in denied {
            XCTAssertThrowsError(try indexer.readLines(path: path).get(), path)
            XCTAssertNil(indexer.readFileWindow(absolutePath: path, aroundLine: 1), path)
        }
    }

    func testLiveSearchAcrossEditsAdditionsAndDeletes() throws {
        for i in 0..<500 {
            try write("Module\(i).swift", "func fetchResource\(i)() {} // 离线只读")
        }
        let indexer = WorkspaceIndexer()
        let brief = indexer.index(profile: profile)
        XCTAssertEqual(brief.indexedFileCount, 500)
        XCTAssertEqual(brief.indexedChunkCount, 0)
        XCTAssertLessThan(brief.promptContext.utf8.count, 2048)
        XCTAssertEqual(indexer.search(query: "离线只读 fetchResource384").first?.chunk.relativePath, "Module384.swift")
        try write("Module384.swift", "func refreshedSymbol() {}")
        XCTAssertEqual(indexer.search(query: "refreshedSymbol").first?.chunk.relativePath, "Module384.swift")
        XCTAssertTrue(try indexer.grepFiles(pattern: "fetchResource384").get().citations.isEmpty)
        let new = try write("Sources/Fresh.swift", "let graceSeconds = 15")
        XCTAssertEqual(indexer.search(query: "Fresh").first?.chunk.relativePath, "Sources/Fresh.swift")
        XCTAssertEqual(try indexer.grepFiles(pattern: "graceSeconds").get().citations, ["Sources/Fresh.swift:1"])
        XCTAssertNotNil(indexer.resolveCitation("Sources/Fresh.swift:1"))
        try FileManager.default.removeItem(at: new)
        XCTAssertNil(indexer.resolveCitation("Sources/Fresh.swift:1"))
        XCTAssertTrue(indexer.search(query: "graceSeconds").isEmpty)
        XCTAssertTrue(try indexer.grepFiles(pattern: "graceSeconds").get().citations.isEmpty)
    }

    func testGrepMergesAdjacentContextAndStopsAfterLimit() throws {
        try write("Policy.swift", "before\ntimeout\ngraceSeconds\nafter\nother\ntimeout")
        let indexer = WorkspaceIndexer()
        _ = indexer.index(profile: profile)
        let result = try indexer.grepFiles(pattern: "timeout|graceSeconds", context: 1, limit: 2).get()
        XCTAssertEqual(result.citations, ["Policy.swift:2", "Policy.swift:3"])
        XCTAssertTrue(result.output.hasPrefix("""
            Policy.swift-1- before
            Policy.swift:2: timeout
            Policy.swift:3: graceSeconds
            Policy.swift-4- after
            """))
        XCTAssertFalse(result.output.contains("other"))
    }

    func testOldestFileRemainsSearchableBeyondFourThousandFiles() throws {
        let old = try write("Old.swift", "let uniqueNeedle = 42")
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: old.path)
        let data = Data("let unrelated = 0".utf8)
        for i in 0..<4000 {
            try data.write(to: root.appendingPathComponent("Other\(i).swift"))
        }
        let indexer = WorkspaceIndexer()
        XCTAssertEqual(indexer.index(profile: profile).indexedFileCount, 4001)
        XCTAssertEqual(indexer.search(query: "uniqueNeedle").first?.chunk.relativePath, "Old.swift")
        XCTAssertEqual(try indexer.grepFiles(pattern: "uniqueNeedle").get().citations, ["Old.swift:1"])
    }

    func testProfilesFuzzyHistoryAndPins() throws {
        let store = try Store(url: temp.appendingPathComponent("history.sqlite"))
        let saved = profile
        XCTAssertEqual(try store.copilotWorkspaceProfiles(), [])
        try store.saveCopilotWorkspaceProfiles([saved])
        XCTAssertEqual(try store.copilotWorkspaceProfiles(), [saved])
        let recent = DayTime.nowMS() - 86_400_000
        let old = recent - 100 * 86_400_000
        for start in [recent, old] {
            try store.upsertConversationSummary(.init(
                day: DayTime.dayKey(forMS: start), conversationStartMS: start, conversationEndMS: start + 60_000,
                title: start == old ? "年度预算" : "存储方案", summary: String(repeating: "讨论结果", count: 105),
                keyPoints: start == old ? [] : ["断网切换离线只读"],
                actionItems: [.init(owner: "同事", task: "核对迁移清单")], model: "test"
            ))
        }
        let question = "上次断网了，离线能只读吗？"
        XCTAssertEqual(try store.rankRelevantHistory(query: question).first?.conversationStartMS, recent)
        let tasks = try store.rankRelevantHistory(query: "迁移清单")
        XCTAssertEqual(tasks.count, 1)
        XCTAssertTrue(tasks[0].snippet.contains("核对迁移清单"))
        let pin = "\(DayTime.dayKey(forMS: old))|\(old)"
        let hits = try store.rankRelevantHistory(query: question, pinnedMeetingKeys: [pin])
        XCTAssertEqual(hits.map(\.conversationStartMS), [old, recent])
        XCTAssertTrue(try store.rankRelevantHistory(query: question, excludingConversationStartMS: recent).isEmpty)
        XCTAssertEqual(try store.rankRelevantHistory(query: "", pinnedMeetingKeys: [pin]).first?.id, pin)
    }

    func testPinnedTranscriptWithoutSummaryIgnoresCutoffAndStopsAtConversationBoundary() throws {
        let store = try Store(url: temp.appendingPathComponent("pins.sqlite"))
        let start = DayTime.nowMS() - 120 * 86_400_000
        let day = DayTime.dayKey(forMS: start)
        let offsets: [(Int64, String)] = [(-500, "上一场"), (0, "确认上线"), (1000, "已合并"),
                                         (2000, "周五复查"), (400_000, "下一场")]
        for (offset, text) in offsets {
            try store.db.execute("""
                INSERT INTO segments(chunkID, startMS, endMS, day, text, mergedIntoID)
                VALUES(1, ?, ?, ?, ?, ?)
                """, [.integer(start + offset), .integer(start + offset + 100), .text(day), .text(text),
                      offset == 1000 ? .integer(-1) : .null])
        }
        let now = DayTime.nowMS()
        try store.upsertConversationSummary(.init(
            day: DayTime.dayKey(forMS: now), conversationStartMS: now, conversationEndMS: now + 1000,
            title: "预算评审", summary: "预算评审", keyPoints: [], actionItems: [], model: "test"))
        let pins = ["\(day)#\(start)", "\(day)|\(start)"]
        for pin in pins {
            let hits = try store.rankRelevantHistory(query: "", pinnedMeetingKeys: [pin])
            XCTAssertEqual(hits.map(\.id), ["\(day)|\(start)"])
            XCTAssertEqual(hits.first?.snippet, "确认上线 周五复查")
        }
        let ranked = try store.rankRelevantHistory(query: "预算评审", pinnedMeetingKeys: pins)
        XCTAssertEqual(ranked.map(\.conversationStartMS), [start, now])
        XCTAssertTrue(try store.rankRelevantHistory(query: "", pinnedMeetingKeys: pins,
                                                   excludingConversationStartMS: start).isEmpty)
        XCTAssertTrue(try store.rankRelevantHistory(query: "", pinnedMeetingKeys: ["\(day)#\(start + 1)"]).isEmpty)
        try store.upsertConversationSummary(.init(
            day: day, conversationStartMS: start, conversationEndMS: start + 3000,
            title: "正式纪要", summary: "已完成", keyPoints: [], actionItems: [], model: "test"))
        XCTAssertEqual(try store.rankRelevantHistory(query: "", pinnedMeetingKeys: pins).map(\.snippet), ["已完成"])
    }

    func testHistoryPerformanceAtSegmentLimit() throws {
        let store = try Store(url: temp.appendingPathComponent("limit.sqlite"))
        let start = DayTime.nowMS() - 86_400_000
        let day = DayTime.dayKey(forMS: start)
        try store.transaction {
            for i in 0...2500 {
                let time = start + Int64(i * 1000)
                let text = i == 0 ? "expired" : i == 1 ? "命中缓存 CacheTarget" : "模拟会议发言，讨论项目进度与下一步计划 \(i)"
                try store.db.execute("INSERT INTO segments(chunkID,startMS,endMS,day,text) VALUES(1,?,?,?,?)",
                                     [.integer(time), .integer(time + 500), .text(day), .text(text)])
            }
        }
        let begin = DispatchTime.now().uptimeNanoseconds
        XCTAssertTrue(try store.rankRelevantHistory(query: "expired").isEmpty)
        let next = DispatchTime.now().uptimeNanoseconds
        XCTAssertEqual(try store.rankRelevantHistory(query: "缓存 CacheTarget").first?.timeMS, start + 1000)
        let end = DispatchTime.now().uptimeNanoseconds
        print("2500 segments (ms) cold=\(Double(next - begin) / 1e6) warm=\(Double(end - next) / 1e6)")
        try store.db.execute("UPDATE segments SET text = '修改后' WHERE startMS = ?", [.integer(start + 1000)])
        XCTAssertTrue(try store.rankRelevantHistory(query: "CacheTarget").isEmpty)
    }

    func testSegmentsWithAndWithoutTranslationColumn() throws {
        let store = try Store(url: temp.appendingPathComponent("segments.sqlite"))
        let start = DayTime.nowMS() - 86_400_000
        let day = DayTime.dayKey(forMS: start)
        let columns = try store.db.query("PRAGMA table_info(segments)", []) { $0.text(1) }
        if columns.contains("translatedText") { try store.db.execute("ALTER TABLE segments DROP COLUMN translatedText") }
        for offset: Int64 in [0, 100, 200] {
            try store.db.execute("""
                INSERT INTO segments(chunkID, startMS, endMS, day, text, refinedText, mergedIntoID)
                VALUES(1, ?, ?, ?, ?, 'revisedToken', ?)
                """, [.integer(start + offset), .integer(start + offset + 90), .text(day),
                      .text(offset == 200 ? "suppressed" : "originalToken"), offset == 200 ? .integer(-1) : .null])
        }
        XCTAssertEqual(try store.rankRelevantHistory(query: "revisedToken").count, 1)
        XCTAssertEqual(try store.rankRelevantHistory(query: "originalToken").count, 1)
        XCTAssertTrue(try store.rankRelevantHistory(query: "suppressed").isEmpty)
        try store.db.execute("ALTER TABLE segments ADD COLUMN translatedText TEXT")
        try store.db.execute("UPDATE segments SET translatedText = '独特译文' WHERE id = 2")
        try store.upsertConversationSummary(.init(
            day: day, conversationStartMS: start, conversationEndMS: start + 300,
            title: "评审", summary: "originalToken", keyPoints: [], actionItems: [], model: "test"
        ))
        XCTAssertEqual(try store.rankRelevantHistory(query: "独特译文").first?.timeMS, start + 100)
        XCTAssertEqual(try store.rankRelevantHistory(query: "originalToken").count, 1)
        XCTAssertTrue(try store.rankRelevantHistory(query: "独特译文", excludingConversationStartMS: start).isEmpty)
    }
}
