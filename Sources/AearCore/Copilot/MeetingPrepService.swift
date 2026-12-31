import Foundation

public struct MeetingPrepOutcome: Equatable, Sendable {
    public var title: String
    public var pulledDocs: [CachedCloudDocRecord]
    public var pullErrors: [String]
    public var matchedMeetingsCount: Int
    public var matchedCodeCitations: [String]
    public var cheatSheetMarkdown: String
    public var glossaryTerms: [String]
    public var oralToCodeSynonyms: [String: [String]]
    public var generatedAtMS: Int64

    public init(
        title: String,
        pulledDocs: [CachedCloudDocRecord] = [],
        pullErrors: [String] = [],
        matchedMeetingsCount: Int = 0,
        matchedCodeCitations: [String] = [],
        cheatSheetMarkdown: String = "",
        glossaryTerms: [String] = [],
        oralToCodeSynonyms: [String: [String]] = [:],
        generatedAtMS: Int64 = DayTime.nowMS()
    ) {
        self.title = title
        self.pulledDocs = pulledDocs
        self.pullErrors = pullErrors
        self.matchedMeetingsCount = matchedMeetingsCount
        self.matchedCodeCitations = matchedCodeCitations
        self.cheatSheetMarkdown = cheatSheetMarkdown
        self.glossaryTerms = glossaryTerms
        self.oralToCodeSynonyms = oralToCodeSynonyms
        self.generatedAtMS = generatedAtMS
    }
}

/// Two-hop pre-meeting preparation service:
/// 1) Parses calendar / pasted meeting invite & pulls embedded Feishu/Tencent Docs into local cache;
/// 2) Hop 1: Searches past meetings, open todos, and pulled cloud docs to discover concrete technical clues;
/// 3) Hop 2: Grounds those clues in the local workspace codebase (`file:line`) and compiles a compact
///    ~1.6KB frozen-prefix cheat sheet + oral-to-code synonym map for <1s live meeting recall.
public enum MeetingPrepService {
    private struct LLMPrepPayload: Decodable {
        var cheatSheet: String?
        var glossary: [String]?
        var synonyms: [String: [String]]?
    }

    public static func prepare(
        inviteText: String,
        calendarTitle: String? = nil,
        calendarAttendees: [String] = [],
        calendarNotes: String? = nil,
        profile: CopilotWorkspaceProfile?,
        workspaceIndexer: WorkspaceIndexer,
        store: Store?,
        cloudDocs: CloudDocsSyncManager?,
        settings: LLMSettings,
        apiKey: String?,
        transport: LLMHTTPTransport = URLSessionLLMTransport()
    ) async -> MeetingPrepOutcome {
        let combinedInvite = [inviteText, calendarNotes ?? ""]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        let parsed = MeetingInviteParser.parse(combinedInvite)
        let effectiveTitle = [calendarTitle ?? "", parsed.title, profile?.name ?? ""]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? "本场会议备战"

        var attendees = calendarAttendees
        for name in parsed.attendees where !attendees.contains(name) {
            attendees.append(name)
        }

        // Step 1: Pull all Feishu & Tencent Docs links from the invite (or search remote by title if none provided).
        var pulledDocs: [CachedCloudDocRecord] = []
        var pullErrors: [String] = []
        if let cloudDocs {
            let linkResult = await cloudDocs.pullLinks(in: combinedInvite, profileID: profile?.id)
            pulledDocs.append(contentsOf: linkResult.pulled)
            pullErrors.append(contentsOf: linkResult.errors)

            if pulledDocs.isEmpty && !effectiveTitle.isEmpty && effectiveTitle != "本场会议备战" {
                let remoteHits = await cloudDocs.searchRemote(query: effectiveTitle, limitPerPlatform: 2)
                for hit in remoteHits.prefix(2) {
                    if let link = CloudDocURLParser.parse(urlString: hit.url),
                       let rec = try? await cloudDocs.pullLink(link, profileID: profile?.id) {
                        pulledDocs.append(rec)
                    }
                }
            }
        }

        // Read excerpts from pulled cloud docs for Hop 1 clue discovery.
        var cloudDocBlocks: [String] = []
        var discoveredSymbols = Set<String>()
        if let cloudDocs {
            for doc in pulledDocs.prefix(6) {
                let fileURL = await cloudDocs.cachedFileURL(for: doc)
                if let body = try? String(contentsOf: fileURL, encoding: .utf8) {
                    let cleanBody = stripFrontmatter(body)
                    let excerpt = String(cleanBody.prefix(1200))
                    cloudDocBlocks.append("[\(doc.platform.displayName)] \(doc.title)（\(doc.sourceURL)）\n\(excerpt)")
                    for sym in FastSearchTokenizer.tokenizeQuery(cleanBody).exactSymbols.prefix(24) {
                        discoveredSymbols.insert(sym)
                    }
                }
            }
        }

        // Step 2 (Hop 1): Search past meetings & open todos matching title + attendees + agenda.
        let agendaText = ([effectiveTitle] + attendees + parsed.agendaLines).joined(separator: " ")
        let pins = profile?.pinnedMeetingKeys ?? []
        let historyHits = (try? store?.rankRelevantHistory(query: agendaText, pinnedMeetingKeys: pins, limit: 5)) ?? []
        for hit in historyHits {
            for sym in FastSearchTokenizer.tokenizeQuery(hit.title + " " + hit.snippet).exactSymbols.prefix(12) {
                discoveredSymbols.insert(sym)
            }
        }

        var openTodosText: [String] = []
        if let store, let manual = try? store.manualTodos() {
            for todo in manual.filter({ !$0.isDone }).prefix(12) {
                let matchesAttendee = attendees.contains { !$0.isEmpty && (todo.owner.contains($0) || todo.task.contains($0)) }
                let matchesTitle = !effectiveTitle.isEmpty && todo.task.localizedCaseInsensitiveContains(String(effectiveTitle.prefix(8)))
                if matchesAttendee || matchesTitle {
                    openTodosText.append("- [\(todo.owner)] \(todo.task)")
                }
            }
        }

        // Step 3 (Hop 2): Ground Hop-1 clues + invite keywords against the local codebase & cached docs.
        let hop2Query = ([agendaText] + Array(discoveredSymbols.prefix(16))).joined(separator: " ")
        let codeHits = workspaceIndexer.search(query: hop2Query, limit: 8, deadline: .now() + .milliseconds(450))
        var codeBlocks: [String] = []
        var codeCitations: [String] = []
        for hit in codeHits {
            codeCitations.append(hit.citation)
            codeBlocks.append("\(hit.citation)\n\(hit.chunk.snippet.prefix(480))")
            for sym in hit.chunk.symbols.prefix(8) {
                discoveredSymbols.insert(sym)
            }
        }

        let deterministicSynonyms = buildHeuristicSynonyms(
            inviteText: agendaText,
            codeHits: codeHits,
            cloudDocs: pulledDocs
        )
        let deterministicGlossary = Array(discoveredSymbols.sorted().prefix(32))
        let deterministicSheet = buildDeterministicCheatSheet(
            title: effectiveTitle,
            attendees: attendees,
            agendaLines: parsed.agendaLines,
            pulledDocs: pulledDocs,
            cloudDocBlocks: cloudDocBlocks,
            historyHits: historyHits,
            openTodos: openTodosText,
            codeHits: codeHits
        )

        // Step 4: Synthesize compact frozen-prefix Cheat-Sheet + Oral↔Code Synonyms via LLM when ready.
        var finalSheet = deterministicSheet
        var finalGlossary = deterministicGlossary
        var finalSynonyms = deterministicSynonyms

        if settings.isReady(apiKey: apiKey) && (!cloudDocBlocks.isEmpty || !historyHits.isEmpty || !codeBlocks.isEmpty || !combinedInvite.isEmpty) {
            if let synthesized = await synthesizeWithLLM(
                title: effectiveTitle,
                attendees: attendees,
                inviteText: String(combinedInvite.prefix(1600)),
                cloudDocBlocks: cloudDocBlocks,
                historyHits: historyHits,
                openTodos: openTodosText,
                codeBlocks: codeBlocks,
                settings: settings,
                apiKey: apiKey,
                transport: transport
            ) {
                if let sheet = synthesized.cheatSheet?.trimmingCharacters(in: .whitespacesAndNewlines), !sheet.isEmpty {
                    finalSheet = String(sheet.prefix(1800))
                }
                if let gloss = synthesized.glossary, !gloss.isEmpty {
                    var merged = gloss.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { $0.count >= 2 }
                    for term in deterministicGlossary where merged.count < 40 && !merged.contains(term) {
                        merged.append(term)
                    }
                    finalGlossary = merged
                }
                if let syns = synthesized.synonyms, !syns.isEmpty {
                    var merged = deterministicSynonyms
                    for (k, values) in syns {
                        let cleanKey = k.trimmingCharacters(in: .whitespacesAndNewlines)
                        let cleanVals = values.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                        guard cleanKey.count >= 2, !cleanVals.isEmpty else { continue }
                        merged[cleanKey] = Array(NSOrderedSet(array: cleanVals + (merged[cleanKey] ?? [])).compactMap { $0 as? String }.prefix(6))
                    }
                    finalSynonyms = merged
                }
            }
        }

        return MeetingPrepOutcome(
            title: effectiveTitle,
            pulledDocs: pulledDocs,
            pullErrors: pullErrors,
            matchedMeetingsCount: historyHits.count,
            matchedCodeCitations: codeCitations,
            cheatSheetMarkdown: finalSheet,
            glossaryTerms: finalGlossary,
            oralToCodeSynonyms: finalSynonyms,
            generatedAtMS: DayTime.nowMS()
        )
    }

    private static func synthesizeWithLLM(
        title: String,
        attendees: [String],
        inviteText: String,
        cloudDocBlocks: [String],
        historyHits: [HistoricalMeetingHit],
        openTodos: [String],
        codeBlocks: [String],
        settings: LLMSettings,
        apiKey: String?,
        transport: LLMHTTPTransport
    ) async -> LLMPrepPayload? {
        let model = settings.model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard settings.enabled, !model.isEmpty else { return nil }

        let system = """
        你是会前备战专家。请把即将召开的会议邀请、已拉取的飞书/腾讯文档、历史会议纪要与本地代码片段，提炼成一份开会时 20 秒扫完、且能直接喂给实时副驾的极简速查包。
        只输出严格 JSON（不要加解释文字）：
        {
          "cheatSheet": "Markdown 速查卡（总字数 ≤ 1200 字），按需包含三小节：### 议程与历史待办、### 云文档核心要点、### 代码与配置锚点（必须带精确 文件:行号 与关键数值）",
          "glossary": ["会上可能被听错的关键中英文术语、类名、函数名、人名，最多 20 个"],
          "synonyms": {"中文口语业务词": ["对应的英文类名或函数名或配置键"]}
        }
        严格基于提供资料，不编造任何不存在的参数、路径或结论。
        """

        var parts: [String] = ["会议主题：\(title)"]
        if !attendees.isEmpty { parts.append("参会人：\(attendees.joined(separator: "、"))") }
        if !inviteText.isEmpty { parts.append("会议邀请与议程：\n\(inviteText)") }
        if !cloudDocBlocks.isEmpty {
            parts.append("已拉取的飞书/腾讯文档：\n" + cloudDocBlocks.joined(separator: "\n---\n").prefix(4200))
        }
        if !historyHits.isEmpty {
            let hist = historyHits.map { "\($0.day) 《\($0.title)》：\($0.snippet.prefix(320))" }.joined(separator: "\n")
            parts.append("历史相关会议：\n\(hist)")
        }
        if !openTodos.isEmpty {
            parts.append("相关未完待办：\n" + openTodos.joined(separator: "\n"))
        }
        if !codeBlocks.isEmpty {
            parts.append("关联代码与本地文档证据：\n" + codeBlocks.joined(separator: "\n---\n").prefix(3600))
        }

        guard let rawContent = try? await LLMClient.completeSummaryPrompt(
            settings: settings,
            apiKey: apiKey,
            systemPrompt: system,
            userPrompt: parts.joined(separator: "\n\n"),
            temperature: 0.1,
            maxTokens: 1400,
            timeoutSeconds: 25,
            transport: transport
        ) else {
            return nil
        }

        let cleaned = stripThinkBlocks(rawContent)
        guard let start = cleaned.firstIndex(of: "{"), let end = cleaned.lastIndex(of: "}"), start <= end,
              let jsonData = String(cleaned[start...end]).data(using: .utf8) else {
            return nil
        }
        return try? JSONDecoder().decode(LLMPrepPayload.self, from: jsonData)
    }

    private static func buildDeterministicCheatSheet(
        title: String,
        attendees: [String],
        agendaLines: [String],
        pulledDocs: [CachedCloudDocRecord],
        cloudDocBlocks: [String],
        historyHits: [HistoricalMeetingHit],
        openTodos: [String],
        codeHits: [WorkspaceSearchHit]
    ) -> String {
        var sections: [String] = []
        var header = "### \(title)"
        if !attendees.isEmpty { header += "\n参会人：\(attendees.joined(separator: "、"))" }
        if !agendaLines.isEmpty {
            header += "\n" + agendaLines.prefix(5).map { "- \($0.prefix(120))" }.joined(separator: "\n")
        }
        sections.append(header)

        if !pulledDocs.isEmpty {
            var lines = ["### 关联飞书 / 腾讯文档（\(pulledDocs.count) 篇）"]
            for (idx, doc) in pulledDocs.prefix(4).enumerated() {
                let preview = idx < cloudDocBlocks.count
                    ? cloudDocBlocks[idx].components(separatedBy: .newlines).dropFirst().prefix(3).joined(separator: " ").prefix(160)
                    : ""
                lines.append("- **[\(doc.platform.displayName)] \(doc.title)**：\(preview)")
            }
            sections.append(lines.joined(separator: "\n"))
        }

        if !historyHits.isEmpty || !openTodos.isEmpty {
            var lines = ["### 历史结论与待办"]
            for hit in historyHits.prefix(3) {
                lines.append("- \(hit.day)《\(hit.title)》：\(hit.snippet.prefix(140))")
            }
            lines.append(contentsOf: openTodos.prefix(4))
            sections.append(lines.joined(separator: "\n"))
        }

        if !codeHits.isEmpty {
            var lines = ["### 本地代码与资料锚点"]
            for hit in codeHits.prefix(5) {
                let oneLine = hit.chunk.snippet.replacingOccurrences(of: "\n", with: " ").prefix(120)
                lines.append("- `\(hit.citation)`：\(oneLine)")
            }
            sections.append(lines.joined(separator: "\n"))
        }

        return String(sections.joined(separator: "\n\n").prefix(1600))
    }

    private static func buildHeuristicSynonyms(
        inviteText: String,
        codeHits: [WorkspaceSearchHit],
        cloudDocs: [CachedCloudDocRecord]
    ) -> [String: [String]] {
        var map: [String: [String]] = [:]
        // Map Chinese phrases from cloud doc titles to code symbols discovered alongside them.
        var seenSyms = Set<String>()
        var topSymbols: [String] = []
        for hit in codeHits {
            for sym in hit.chunk.symbols where topSymbols.count < 6 && seenSyms.insert(sym).inserted {
                topSymbols.append(sym)
            }
        }
        for doc in cloudDocs where !topSymbols.isEmpty {
            let key = doc.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if key.count >= 2 && key.count <= 24 {
                map[key] = topSymbols
            }
        }
        return map
    }

    private static func stripFrontmatter(_ text: String) -> String {
        guard text.hasPrefix("---") else { return text }
        let lines = text.components(separatedBy: .newlines)
        if let endIdx = lines.dropFirst().firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "---" }) {
            return lines.dropFirst(endIdx + 1).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text
    }

    private static func stripThinkBlocks(_ text: String) -> String {
        var result = text
        while let open = result.range(of: "<think>"), let close = result.range(of: "</think>", range: open.upperBound..<result.endIndex) {
            result.removeSubrange(open.lowerBound..<close.upperBound)
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
