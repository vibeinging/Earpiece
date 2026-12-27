import Foundation

// The coordinator saves day#start, while search results use day|start.
struct CopilotMeetingPins {
    let keys: Set<String>
    let startsByDay: [String: Set<Int64>]

    init(_ values: [String]) {
        keys = Set(values)
        var days = [String: Set<Int64>]()
        for key in keys {
            let parts = key.split(maxSplits: 1, whereSeparator: { "#|:".contains($0) })
            guard parts.count == 2, let start = Int64(parts[1]) else { continue }
            days[String(parts[0]), default: []].insert(start)
        }
        startsByDay = days
    }

    func contains(day: String, start: Int64) -> Bool {
        startsByDay[day]?.contains(start) == true || keys.contains(String(start))
            || keys.contains("sum-\(day)-\(start)")
    }
}

extension Store {
    private static let profilesKey = "copilot.workspace_profiles.v1"

    public func copilotWorkspaceProfiles() throws -> [CopilotWorkspaceProfile] {
        let rows = try db.query("SELECT value FROM meta WHERE key = ?", [.text(Self.profilesKey)]) { $0.text(0) }
        guard let json = rows.first else { return [] }
        return try JSONDecoder().decode([CopilotWorkspaceProfile].self, from: Data(json.utf8))
    }

    public func saveCopilotWorkspaceProfiles(_ profiles: [CopilotWorkspaceProfile]) throws {
        try setValue(Self.profilesKey, profiles)
    }

    private struct HistoryDocument {
        var hit: HistoricalMeetingHit
        var pinned: Bool
        var length = 0
        var matches: [String: (count: Int, weight: Double)] = [:]
    }

    private struct SpeechRow: Equatable {
        let day: String
        let start: Int64
        let end: Int64
        let body: String
    }

    // Compare the actual rows, including refinements and translations. A row count or
    // last insertion ID alone would miss edits and merges. Keep one window per live Store.
    private final class SpeechIndex {
        let rows: [SpeechRow]
        var postings = [String: [Int: Int]]()
        var lengths = [Int]()

        init(_ rows: [SpeechRow]) {
            self.rows = rows
            for (index, row) in rows.enumerated() {
                let tokens = FastSearchTokenizer.tokenizeForIndex(row.body)
                lengths.append(tokens.length)
                for (term, count) in tokens.termFrequencies {
                    postings[term, default: [:]][index] = count
                }
            }
        }
    }

    private static let speechLock = NSLock()
    private static let speechIndexes = NSMapTable<Store, SpeechIndex>.weakToStrongObjects()

    private func speechIndex(for rows: [SpeechRow]) -> SpeechIndex {
        let previous = Self.speechLock.withLock { Self.speechIndexes.object(forKey: self) }
        if let previous, previous.rows == rows { return previous }
        let index = SpeechIndex(rows)
        Self.speechLock.withLock { Self.speechIndexes.setObject(index, forKey: self) }
        return index
    }

    public func rankRelevantHistory(
        query: String, pinnedMeetingKeys: [String] = [], excludingConversationStartMS: Int64? = nil,
        limitDays: Int = 90, limit: Int = 5
    ) throws -> [HistoricalMeetingHit] {
        guard limit > 0 else { return [] }
        let terms = Set(FastSearchTokenizer.tokenizeQuery(query).terms)
        let pins = CopilotMeetingPins(pinnedMeetingKeys)
        guard !terms.isEmpty || !pins.keys.isEmpty else { return [] }
        let now = DayTime.nowMS()
        let days = min(max(0, limitDays), 365_000)
        let cutoff = days == 0 ? "" : DayTime.dayKey(forMS: now - Int64(days) * 86_400_000)
        let summaries = try recentConversationSummaries(limitDays: pins.keys.isEmpty ? days : 0)
        var candidates = [HistoryDocument]()
        var frequencies = [String: Int]()
        var totalLength = 0
        var documentCount = 0

        func add(day: String, start: Int64, time: Int64, title: String, body: String,
                 summary: Bool, pinned: Bool = false, speechLength: Int = 0, speechTerms: [String: Int] = [:]) {
            guard start != excludingConversationStartMS else { return }
            let key = "\(day)|\(start)"
            var candidate = HistoryDocument(hit: HistoricalMeetingHit(
                id: key, day: day, conversationStartMS: start, timeMS: time,
                title: title, snippet: "", score: 0, citation: ""
            ), pinned: pinned)
            func include(_ text: String, weight: Double) {
                let tokens = FastSearchTokenizer.tokenizeForIndex(text)
                candidate.length += tokens.length
                for term in terms {
                    guard let count = tokens.termFrequencies[term] else { continue }
                    let previous = candidate.matches[term] ?? (0, 0)
                    candidate.matches[term] = (previous.0 + count, max(previous.1, weight))
                }
            }
            if summary {
                include(title, weight: 3)
                include(body, weight: 2)
            } else {
                candidate.length = speechLength
                candidate.matches = speechTerms.mapValues { ($0, 1) }
            }
            totalLength += candidate.length
            documentCount += 1
            guard pinned || !candidate.matches.isEmpty else { return }
            for term in candidate.matches.keys { frequencies[term, default: 0] += 1 }
            candidate.hit.snippet = body
            candidates.append(candidate)
        }

        for record in summaries {
            let day = record.day
            let start = record.conversationStartMS
            let pinned = pins.contains(day: day, start: start)
            guard pinned || day >= cutoff else { continue }
            let tasks = record.actionItems.map { "\($0.owner) \($0.task)" }
            let body = ([record.summary] + record.keyPoints + tasks).filter { !$0.isEmpty }.joined(separator: " · ")
            add(day: day, start: start, time: start, title: record.title, body: body, summary: true, pinned: pinned)
        }

        // Explicit pins are independent of the query, date cutoff and recent 2500-row window.
        for (day, starts) in pins.startsByDay {
            let summarized = Set(summaries.lazy.filter { $0.day == day }.map(\.conversationStartMS))
            let boundaries = starts.union(summarized).sorted()
            for start in starts.subtracting(summarized) where start != excludingConversationStartMS {
                let end = boundaries.first { $0 > start } ?? Int64.max
                guard let excerpt = try pinnedExcerpt(day: day, start: start, before: end) else { continue }
                add(day: day, start: start, time: start, title: "对话记录", body: excerpt, summary: true, pinned: true)
            }
        }

        if !terms.isEmpty {
            let columns = try db.query("PRAGMA table_info(segments)", []) { $0.text(1) }
            let translation = columns.contains("translatedText") ? "COALESCE(translatedText, '')" : "''"
            let segments = try db.query(
                """
                SELECT day, startMS, endMS, text || ' ' || COALESCE(refinedText, '') || ' ' || \(translation)
                FROM segments WHERE mergedIntoID IS NULL AND day >= ?
                ORDER BY startMS DESC, id DESC LIMIT 2500
                """, [.text(cutoff)]
            ) { SpeechRow(day: $0.text(0), start: $0.integer(1), end: $0.integer(2), body: $0.text(3)) }
            let index = speechIndex(for: segments)
            var matches = [Int: [String: Int]]()
            for term in terms {
                guard let posting = index.postings[term] else { continue }
                for (row, count) in posting { matches[row, default: [:]][term] = count }
            }

            // Walk both lists chronologically. A summary's explicit interval takes precedence
            // over the silence gap used for meetings without a summary.
            var pending = summaries[...]
            var active: ConversationSummaryRecord?
            var groupStart: Int64?
            var lastEnd: Int64 = 0
            var lastDay = ""
            for i in segments.indices.reversed() {
                let row = segments[i]
                let (day, time, end) = (row.day, row.start, row.end)
                while let next = pending.last, next.conversationStartMS <= time {
                    active = pending.removeLast()
                }
                let start: Int64
                let title: String
                if let record = active, record.day == day, time <= record.conversationEndMS {
                    start = record.conversationStartMS
                    title = record.title
                    groupStart = nil
                } else {
                    if groupStart == nil || day != lastDay || time - lastEnd >= ConversationGrouper.defaultGapMS
                        || pins.startsByDay[day]?.contains(time) == true {
                        groupStart = time
                        lastEnd = end
                    }
                    lastEnd = max(lastEnd, end)
                    lastDay = day
                    start = groupStart ?? time
                    title = "对话记录"
                }
                guard start != excludingConversationStartMS else { continue }
                if let matched = matches[i] {
                    add(day: day, start: start, time: time, title: title, body: row.body, summary: false,
                        speechLength: index.lengths[i], speechTerms: matched)
                } else {
                    documentCount += 1
                    totalLength += index.lengths[i]
                }
            }
        }

        let average = Double(totalLength) / Double(max(1, documentCount))
        var best = [String: HistoryDocument]()
        for var document in candidates {
            for (term, match) in document.matches {
                let score = FastSearchTokenizer.bm25(
                    frequency: match.count, length: document.length, average: average,
                    documents: documentCount, matches: frequencies[term] ?? 0
                )
                document.hit.score += score * match.weight * (term.hasPrefix("u:") ? 0.08 : 1)
            }
            let age = max(0, (Double(now) - Double(document.hit.timeMS)) / 86_400_000)
            document.hit.score /= 1 + age * 0.04
            let id = document.hit.id
            if let other = best[id], other.pinned || other.hit.score >= document.hit.score { continue }
            best[id] = document
        }
        return best.values.sorted {
            if $0.pinned != $1.pinned { return $0.pinned }
            if $0.hit.score != $1.hit.score { return $0.hit.score > $1.hit.score }
            return $0.hit.timeMS > $1.hit.timeMS
        }.prefix(limit).map { document in
            var hit = document.hit
            hit.citation = "\(hit.day) \(DayTime.clockString(forMS: hit.timeMS)) \(hit.title)"
            let body = hit.snippet.trimmingCharacters(in: .whitespacesAndNewlines)
            var offset = body.startIndex
            if body.count > 400 {
                // Keep late key points, tasks and translations visible in the cited excerpt.
                let terms = document.matches.keys.filter { !$0.hasPrefix("u:") }.sorted {
                    $0.count == $1.count ? $0 < $1 : $0.count > $1.count
                }
                for term in terms {
                    guard let match = body.range(of: term, options: .caseInsensitive) else { continue }
                    offset = body.index(match.lowerBound, offsetBy: -100, limitedBy: body.startIndex) ?? body.startIndex
                    break
                }
            }
            hit.snippet = String(body[offset...].prefix(400))
            return hit
        }
    }

    private func pinnedExcerpt(day: String, start: Int64, before end: Int64) throws -> String? {
        // Read only the opening utterances. Do not attach the next meeting to a stale pin.
        let rows = try db.query(
            """
            SELECT id, chunkID, startMS, endMS, text FROM segments
            WHERE day = ? AND startMS >= ? AND startMS < ? AND mergedIntoID IS NULL
            ORDER BY startMS, id LIMIT 64
            """, [.text(day), .integer(start), .integer(end)]
        ) { row in
            SegmentRecord(id: row.integer(0), chunkID: row.integer(1), startMS: row.integer(2),
                          endMS: row.integer(3), day: day, text: row.text(4))
        }
        guard rows.first?.startMS == start,
              let conversation = ConversationGrouper.group(rows).first else { return nil }
        let excerpt = conversation.segments.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }.joined(separator: " ")
        return excerpt.isEmpty ? nil : String(excerpt.prefix(400))
    }
}
