import Foundation

/// A single AI-extracted action item anchored to the conversation's wall-clock audio.
public struct ActionItem: Codable, Equatable, Hashable, Sendable, Identifiable {
    public var id: String
    public var owner: String
    public var task: String
    public var timeMS: Int64?
    public var segmentID: Int64?
    public var isDone: Bool

    public init(
        id: String = UUID().uuidString,
        owner: String,
        task: String,
        timeMS: Int64? = nil,
        segmentID: Int64? = nil,
        isDone: Bool = false
    ) {
        self.id = id
        self.owner = owner
        self.task = task
        self.timeMS = timeMS
        self.segmentID = segmentID
        self.isDone = isDone
    }

    private enum CodingKeys: String, CodingKey {
        case id, owner, task, timeMS, segmentID, isDone
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(String.self, forKey: .id)) ?? UUID().uuidString
        owner = (try? c.decode(String.self, forKey: .owner)) ?? "待定"
        task = try c.decode(String.self, forKey: .task)
        timeMS = try? c.decodeIfPresent(Int64.self, forKey: .timeMS)
        segmentID = try? c.decodeIfPresent(Int64.self, forKey: .segmentID)
        isDone = (try? c.decode(Bool.self, forKey: .isDone)) ?? false
    }
}

/// A user-created or AI-agent-created todo item persisted locally alongside AI-extracted action items.
public struct ManualTodoRecord: Codable, Equatable, Hashable, Sendable, Identifiable {
    public var id: String
    public var task: String
    public var owner: String
    public var day: String
    public var createdMS: Int64
    public var isDone: Bool
    public var sourceTitle: String?
    public var conversationStartMS: Int64?

    public init(
        id: String = UUID().uuidString,
        task: String,
        owner: String = "我",
        day: String = DayTime.dayKey(for: Date()),
        createdMS: Int64 = DayTime.nowMS(),
        isDone: Bool = false,
        sourceTitle: String? = nil,
        conversationStartMS: Int64? = nil
    ) {
        self.id = id
        self.task = task
        self.owner = owner
        self.day = day
        self.createdMS = createdMS
        self.isDone = isDone
        self.sourceTitle = sourceTitle
        self.conversationStartMS = conversationStartMS
    }
}

/// Unified search result returned by `Store.searchAll` across AI summaries, todos, notes, and transcript segments.
public struct GlobalSearchHit: Equatable, Sendable, Identifiable {
    public enum Kind: String, Equatable, Sendable {
        case summary
        case todo
        case note
        case segment
    }

    public var id: String
    public var kind: Kind
    public var day: String
    public var timeMS: Int64
    public var conversationStartMS: Int64?
    public var segment: SegmentRecord?
    public var speakerID: String?
    public var speakerLabel: String?
    public var title: String
    public var snippet: String

    public init(
        id: String,
        kind: Kind,
        day: String,
        timeMS: Int64,
        conversationStartMS: Int64? = nil,
        segment: SegmentRecord? = nil,
        speakerID: String? = nil,
        speakerLabel: String? = nil,
        title: String,
        snippet: String
    ) {
        self.id = id
        self.kind = kind
        self.day = day
        self.timeMS = timeMS
        self.conversationStartMS = conversationStartMS
        self.segment = segment
        self.speakerID = speakerID
        self.speakerLabel = speakerLabel
        self.title = title
        self.snippet = snippet
    }
}

/// Cached AI summary, key points, and action items for one `Conversation` on a given day.
public struct ConversationSummaryRecord: Codable, Equatable, Sendable, Identifiable {
    public var day: String
    public var conversationStartMS: Int64
    public var conversationEndMS: Int64
    public var title: String
    public var summary: String
    public var keyPoints: [String]
    public var actionItems: [ActionItem]
    public var dismissedActionTasks: [String]
    public var model: String
    public var updatedMS: Int64

    public var id: Int64 { conversationStartMS }

    /// True when `summary` already carries structured Markdown sections (e.g. `### 核心结论`).
    public var hasStructuredMarkdown: Bool {
        let trimmed = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return trimmed.hasPrefix("### ")
            || trimmed.hasPrefix("## ")
            || trimmed.contains("\n### ")
            || trimmed.contains("\n## ")
            || trimmed.contains("\n- **")
    }

    /// Unified Markdown representation for both new five-section executive summaries and
    /// legacy paragraph + flat `keyPoints` summaries.
    public var renderedMarkdown: String {
        let cleanSummary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        if hasStructuredMarkdown || keyPoints.isEmpty {
            return cleanSummary
        }
        let bullets = keyPoints
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .map { "- \($0)" }
            .joined(separator: "\n")
        if cleanSummary.isEmpty { return bullets }
        return bullets.isEmpty ? cleanSummary : "\(cleanSummary)\n\n\(bullets)"
    }

    /// Clean plain-text preview stripped of Markdown headings, bold category headers, and bullets
    /// for 2-line sidebar cards and menu-bar previews.
    public var plainPreviewText: String {
        let lines = summary
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")
        var parts: [String] = []
        for raw in lines {
            var line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            if line.hasPrefix("#") { continue }
            for prefix in ["- ", "* ", "• ", "◦ "] {
                if line.hasPrefix(prefix) {
                    line = String(line.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                    break
                }
            }
            if line.hasPrefix("**"), line.hasSuffix("**"),
               !line.contains("："), !line.contains(":") {
                continue
            }
            line = line
                .replacingOccurrences(of: "**", with: "")
                .replacingOccurrences(of: "`", with: "")
                .trimmingCharacters(in: .whitespaces)
            if !line.isEmpty {
                parts.append(line)
            }
        }
        if !parts.isEmpty {
            return parts.joined(separator: " ")
        }
        return keyPoints
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }

    public init(
        day: String,
        conversationStartMS: Int64,
        conversationEndMS: Int64,
        title: String,
        summary: String,
        keyPoints: [String],
        actionItems: [ActionItem],
        dismissedActionTasks: [String] = [],
        model: String,
        updatedMS: Int64 = DayTime.nowMS()
    ) {
        self.day = day
        self.conversationStartMS = conversationStartMS
        self.conversationEndMS = conversationEndMS
        self.title = title
        self.summary = summary
        self.keyPoints = keyPoints
        self.actionItems = actionItems
        self.dismissedActionTasks = dismissedActionTasks
        self.model = model
        self.updatedMS = updatedMS
    }

    /// Reconciles newly generated AI action items with the user's previous check-offs and deletions
    /// so re-summarizing an updated conversation never wipes out completed or dismissed todos.
    public static func reconcileActionItems(
        incoming: [ActionItem],
        previous: ConversationSummaryRecord?,
        filterDismissed: Bool
    ) -> (actionItems: [ActionItem], dismissedActionTasks: [String]) {
        guard let previous else { return (incoming, []) }
        let dismissed = previous.dismissedActionTasks
        var usedPrevDoneIDs: Set<String> = []
        var merged: [ActionItem] = []

        for var item in incoming {
            if filterDismissed, dismissed.contains(where: { tasksMatch($0, item.task) }) {
                continue
            }
            if let doneMatch = previous.actionItems.first(where: { prev in
                guard prev.isDone, !usedPrevDoneIDs.contains(prev.id) else { return false }
                if tasksMatch(prev.task, item.task) { return true }
                if let prevSeg = prev.segmentID, let currSeg = item.segmentID, prevSeg == currSeg,
                   characterBigramJaccard(prev.task, item.task) >= 0.30 {
                    return true
                }
                return false
            }) {
                item.isDone = true
                item.id = doneMatch.id
                usedPrevDoneIDs.insert(doneMatch.id)
            }
            merged.append(item)
        }
        return (merged, dismissed)
    }

    public static func normalizeTaskText(_ text: String) -> String {
        let folded = text.lowercased()
        let allowed = CharacterSet.alphanumerics
        var scalars = String.UnicodeScalarView()
        for scalar in folded.unicodeScalars {
            if allowed.contains(scalar) || scalar.properties.isIdeographic {
                scalars.append(scalar)
            }
        }
        return String(scalars)
    }

    public static func tasksMatch(_ lhs: String, _ rhs: String) -> Bool {
        let a = normalizeTaskText(lhs)
        let b = normalizeTaskText(rhs)
        guard !a.isEmpty, !b.isEmpty else { return false }
        if a == b { return true }
        if a.count >= 4, b.count >= 4, (a.contains(b) || b.contains(a)) {
            return true
        }
        return characterBigramJaccard(a, b) >= 0.55
    }

    private static func characterBigramJaccard(_ lhs: String, _ rhs: String) -> Double {
        let a = Array(normalizeTaskText(lhs))
        let b = Array(normalizeTaskText(rhs))
        guard a.count >= 2, b.count >= 2 else {
            return a == b && !a.isEmpty ? 1.0 : 0.0
        }
        var setA = Set<String>()
        for i in 0..<(a.count - 1) { setA.insert("\(a[i])\(a[i + 1])") }
        var setB = Set<String>()
        for i in 0..<(b.count - 1) { setB.insert("\(b[i])\(b[i + 1])") }
        let intersection = setA.intersection(setB).count
        let union = setA.union(setB).count
        return union > 0 ? Double(intersection) / Double(union) : 0.0
    }
}

public extension Store {
    func upsertConversationSummary(_ record: ConversationSummaryRecord) throws {
        let encoder = JSONEncoder()
        let keyPointsJSON = String(decoding: try encoder.encode(record.keyPoints), as: UTF8.self)
        let actionItemsJSON = String(decoding: try encoder.encode(record.actionItems), as: UTF8.self)
        let dismissedTasksJSON = String(decoding: try encoder.encode(record.dismissedActionTasks), as: UTF8.self)

        try db.execute(
            """
            INSERT INTO conversation_summaries (
                day, conversationStartMS, conversationEndMS, title, summary,
                keyPointsJSON, actionItemsJSON, dismissedTasksJSON, model, updatedMS
            )
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(day, conversationStartMS) DO UPDATE SET
                conversationEndMS = excluded.conversationEndMS,
                title = excluded.title,
                summary = excluded.summary,
                keyPointsJSON = excluded.keyPointsJSON,
                actionItemsJSON = excluded.actionItemsJSON,
                dismissedTasksJSON = excluded.dismissedTasksJSON,
                model = excluded.model,
                updatedMS = excluded.updatedMS
            """,
            [
                .text(record.day),
                .integer(record.conversationStartMS),
                .integer(record.conversationEndMS),
                .text(record.title),
                .text(record.summary),
                .text(keyPointsJSON),
                .text(actionItemsJSON),
                .text(dismissedTasksJSON),
                .text(record.model),
                .integer(record.updatedMS),
            ]
        )
    }

    func conversationSummaries(onDay day: String) throws -> [ConversationSummaryRecord] {
        let decoder = JSONDecoder()
        return try db.query(
            """
            SELECT day, conversationStartMS, conversationEndMS, title, summary,
                   keyPointsJSON, actionItemsJSON, dismissedTasksJSON, model, updatedMS
            FROM conversation_summaries
            WHERE day = ?
            ORDER BY conversationStartMS
            """,
            [.text(day)]
        ) { s in
            let keyPoints = (try? decoder.decode([String].self, from: Data(s.text(5).utf8))) ?? []
            let actionItems = (try? decoder.decode([ActionItem].self, from: Data(s.text(6).utf8))) ?? []
            let dismissedTasks = (try? decoder.decode([String].self, from: Data(s.text(7).utf8))) ?? []
            return ConversationSummaryRecord(
                day: s.text(0),
                conversationStartMS: s.integer(1),
                conversationEndMS: s.integer(2),
                title: s.text(3),
                summary: s.text(4),
                keyPoints: keyPoints,
                actionItems: actionItems,
                dismissedActionTasks: dismissedTasks,
                model: s.text(8),
                updatedMS: s.integer(9)
            )
        }
    }

    func deleteConversationSummary(day: String, conversationStartMS: Int64) throws {
        try db.execute(
            "DELETE FROM conversation_summaries WHERE day = ? AND conversationStartMS = ?",
            [.text(day), .integer(conversationStartMS)]
        )
    }

    func recentConversationSummaries(limitDays: Int = 14) throws -> [ConversationSummaryRecord] {
        let decoder = JSONDecoder()
        let cutoffDay: String? = limitDays > 0
            ? DayTime.dayKey(for: Date().addingTimeInterval(TimeInterval(-limitDays * 86_400)))
            : nil
        let decode: (SQLiteStatement) -> ConversationSummaryRecord = { s in
            let keyPoints = (try? decoder.decode([String].self, from: Data(s.text(5).utf8))) ?? []
            let actionItems = (try? decoder.decode([ActionItem].self, from: Data(s.text(6).utf8))) ?? []
            let dismissedTasks = (try? decoder.decode([String].self, from: Data(s.text(7).utf8))) ?? []
            return ConversationSummaryRecord(
                day: s.text(0),
                conversationStartMS: s.integer(1),
                conversationEndMS: s.integer(2),
                title: s.text(3),
                summary: s.text(4),
                keyPoints: keyPoints,
                actionItems: actionItems,
                dismissedActionTasks: dismissedTasks,
                model: s.text(8),
                updatedMS: s.integer(9)
            )
        }
        if let cutoffDay {
            return try db.query(
                """
                SELECT day, conversationStartMS, conversationEndMS, title, summary,
                       keyPointsJSON, actionItemsJSON, dismissedTasksJSON, model, updatedMS
                FROM conversation_summaries
                WHERE day >= ?
                ORDER BY conversationStartMS DESC
                """,
                [.text(cutoffDay)]
            ) { decode($0) }
        } else {
            return try db.query(
                """
                SELECT day, conversationStartMS, conversationEndMS, title, summary,
                       keyPointsJSON, actionItemsJSON, dismissedTasksJSON, model, updatedMS
                FROM conversation_summaries
                ORDER BY conversationStartMS DESC
                """,
                []
            ) { decode($0) }
        }
    }

    @discardableResult
    func setActionItemDone(day: String, conversationStartMS: Int64, actionItemID: String, isDone: Bool) throws -> Bool {
        try updateActionItem(day: day, startMS: conversationStartMS, itemID: actionItemID) { target, idx in
            target.actionItems[idx].isDone = isDone
        }
    }

    @discardableResult
    func deleteActionItem(day: String, conversationStartMS: Int64, actionItemID: String) throws -> Bool {
        try updateActionItem(day: day, startMS: conversationStartMS, itemID: actionItemID) { target, idx in
            let removed = target.actionItems.remove(at: idx)
            let trimmedTask = removed.task.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedTask.isEmpty,
               !target.dismissedActionTasks.contains(where: { ConversationSummaryRecord.tasksMatch($0, trimmedTask) }) {
                target.dismissedActionTasks.append(trimmedTask)
            }
        }
    }

    private func updateActionItem(
        day: String, startMS: Int64, itemID: String, change: (inout ConversationSummaryRecord, Int) -> Void
    ) throws -> Bool {
        var changed = false
        try transaction {
            let summaries = try conversationSummaries(onDay: day)
            guard var target = summaries.first(where: { $0.conversationStartMS == startMS }),
                  let idx = target.actionItems.firstIndex(where: { $0.id == itemID }) else { return }
            change(&target, idx)
            target.updatedMS = DayTime.nowMS()
            try Task.checkCancellation()
            try upsertConversationSummary(target)
            changed = true
        }
        return changed
    }

    func manualTodos() throws -> [ManualTodoRecord] {
        let rows: [String] = try db.query("SELECT value FROM meta WHERE key = 'manual_todos'", []) { $0.text(0) }
        guard let raw = rows.first, let data = raw.data(using: .utf8) else { return [] }
        return try JSONDecoder().decode([ManualTodoRecord].self, from: data)
    }

    /// Acquire the SQLite write lock before reading so other clients cannot overwrite a concurrent edit.
    func updateManualTodos(_ change: (inout [ManualTodoRecord]) throws -> Void) throws {
        try transaction {
            try Task.checkCancellation()
            let original = try manualTodos()
            var items = original
            try change(&items)
            try Task.checkCancellation()
            if items != original { try saveManualTodos(items) }
        }
    }

    func saveManualTodos(_ items: [ManualTodoRecord]) throws {
        let data = try JSONEncoder().encode(items)
        let json = String(decoding: data, as: UTF8.self)
        try db.execute(
            "INSERT OR REPLACE INTO meta(key, value) VALUES('manual_todos', ?)",
            [.text(json)]
        )
    }
}
