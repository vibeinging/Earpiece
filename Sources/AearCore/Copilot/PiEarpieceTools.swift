import Foundation
#if os(macOS)
import EventKit
#endif

// MARK: - 9. read_live_transcript

public struct PiReadLiveTranscriptTool: PiAgentTool {
    private let store: Store?
    private let liveSnapshotURL: URL?

    public init(store: Store?, liveSnapshotURL: URL? = nil) {
        self.store = store
        self.liveSnapshotURL = liveSnapshotURL
    }

    public let name = "read_live_transcript"
    public let promptSnippet = "Read live ongoing speech currently being recorded and recent utterances from the last few minutes"
    public let promptGuidelines = [
        "Use read_live_transcript when asked what is being said right now or in the last few minutes of an ongoing meeting.",
    ]

    public var definition: LLMToolDefinition {
        LLMToolDefinition(
            name: name,
            description: "Read the live in-progress speech transcript (unsealed real-time utterances from live.json plus recently committed segments from the last N minutes).",
            parameters: [
                "type": .string("object"),
                "properties": .object([
                    "minutes": .object([
                        "type": .string("integer"),
                        "description": .string("How many recent minutes of committed segments to include alongside live utterances (default: 15, max: 120)."),
                    ]),
                    "limit": .object([
                        "type": .string("integer"),
                        "description": .string("Maximum number of lines to return (default: 80, max: 200)."),
                    ]),
                ]),
            ]
        )
    }

    public func execute(arguments: [String: JSONValue]) async -> PiToolExecutionResult {
        let minutes = max(1, min(arguments["minutes"]?.intValue ?? 15, 120))
        let limit = max(1, min(arguments["limit"]?.intValue ?? 80, 200))
        let nowMS = DayTime.nowMS()
        let sinceMS = nowMS - Int64(minutes) * 60_000

        var sections: [String] = []
        var liveLines: [String] = []

        let snapshotURL = liveSnapshotURL ?? StorageLayout.liveTranscriptURL
        if let data = try? Data(contentsOf: snapshotURL),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let utterances = obj["utterances"] as? [[String: Any]], !utterances.isEmpty {
            let updatedAtMS = (obj["updatedAtMS"] as? Int64)
                ?? (obj["updatedAtMS"] as? NSNumber)?.int64Value
                ?? nowMS
            if nowMS - updatedAtMS <= 15 * 60_000 {
                for item in utterances.suffix(limit) {
                    guard let text = (item["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !text.isEmpty else { continue }
                    let startMS = (item["startMS"] as? Int64)
                        ?? (item["startMS"] as? NSNumber)?.int64Value
                        ?? updatedAtMS
                    let isFinal = (item["isFinal"] as? Bool) ?? true
                    let speaker = (item["speakerName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let track = (item["track"] as? String) ?? ""
                    let label: String
                    if !speaker.isEmpty {
                        label = speaker
                    } else if track == "me" {
                        label = "我"
                    } else if track == "peer" {
                        label = "对方"
                    } else {
                        label = ""
                    }
                    let prefix = label.isEmpty ? "" : "\(label): "
                    let draftTag = isFinal ? "" : " [识别中]"
                    var line = "[\(DayTime.clockString(forMS: startMS))] \(prefix)\(text)\(draftTag)"
                    if let zh = (item["translatedText"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !zh.isEmpty {
                        line += " / \(zh)"
                    }
                    liveLines.append(line)
                }
            }
        }

        if !liveLines.isEmpty {
            sections.append("## Live Unsealed Utterances (active recording)\n" + liveLines.joined(separator: "\n"))
        }

        var committedLines: [String] = []
        if let store, let recent = try? store.segments(sinceMS: sinceMS) {
            for seg in recent.suffix(limit) {
                let clock = DayTime.clockString(forMS: seg.startMS)
                let speaker = seg.displaySpeaker.map { "\($0): " } ?? ""
                var line = "[\(clock)] \(speaker)\(seg.displayText)"
                if let zh = seg.translatedText?.trimmingCharacters(in: .whitespacesAndNewlines), !zh.isEmpty {
                    line += " / \(zh)"
                }
                committedLines.append(line)
            }
        }

        if !committedLines.isEmpty {
            sections.append("## Recent Committed Transcript (last \(minutes) min)\n" + committedLines.joined(separator: "\n"))
        }

        if sections.isEmpty {
            return PiToolExecutionResult(
                content: "No active live recording or recent transcript found in the last \(minutes) minutes.",
                isError: false,
                summary: "近 \(minutes) 分钟无实时语音"
            )
        }
        return PiToolExecutionResult(
            content: sections.joined(separator: "\n\n"),
            isError: false,
            summary: "读取实时语音 \(liveLines.count + committedLines.count) 句"
        )
    }
}

// MARK: - 10. search_by_speaker

public struct PiSearchBySpeakerTool: PiAgentTool {
    private let store: Store?

    public init(store: Store?) {
        self.store = store
    }

    public let name = "search_by_speaker"
    public let promptSnippet = "List known speakers or search utterances spoken by a specific person across meetings"
    public let promptGuidelines = [
        "Use search_by_speaker when asked what a specific person said across meetings (or pass empty speaker to list all known speakers).",
    ]

    public var definition: LLMToolDefinition {
        LLMToolDefinition(
            name: name,
            description: "Search recorded utterances spoken by a specific person across Earpiece meetings (using speaker profiles and voiceprint labels). Leave 'speaker' empty to list all known speakers and utterance counts.",
            parameters: [
                "type": .string("object"),
                "properties": .object([
                    "speaker": .object([
                        "type": .string("string"),
                        "description": .string("Speaker name or label to filter by (e.g. '于阳', '我', '张三'). Leave empty to list all speakers."),
                    ]),
                    "query": .object([
                        "type": .string("string"),
                        "description": .string("Optional keyword filter inside that speaker's utterances."),
                    ]),
                    "days": .object([
                        "type": .string("integer"),
                        "description": .string("How many past days to search (default: 90)."),
                    ]),
                    "limit": .object([
                        "type": .string("integer"),
                        "description": .string("Maximum number of utterances to return (default: 35, max: 100)."),
                    ]),
                ]),
            ]
        )
    }

    public func execute(arguments: [String: JSONValue]) async -> PiToolExecutionResult {
        guard let store else {
            return PiToolExecutionResult(content: "Meeting history store is unavailable.", isError: true, summary: "历史库不可用")
        }
        let speaker = arguments["speaker"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let query = arguments["query"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let days = max(1, min(arguments["days"]?.intValue ?? 90, 3650))
        let limit = max(1, min(arguments["limit"]?.intValue ?? 35, 100))
        let sinceDay = DayTime.dayKey(forMS: DayTime.nowMS() - Int64(days) * 86_400_000)

        do {
            if speaker.isEmpty {
                let counts = try store.speakerUtteranceCounts(sinceDay: sinceDay)
                if counts.isEmpty {
                    return PiToolExecutionResult(content: "No labelled speakers found in the last \(days) days.", isError: false, summary: "暂无已标注发言人")
                }
                let lines = counts.prefix(40).map { item in
                    "- \(item.label): \(item.count) utterances"
                }
                return PiToolExecutionResult(
                    content: "Known speakers (last \(days) days):\n" + lines.joined(separator: "\n"),
                    isError: false,
                    summary: "列出 \(counts.count) 位发言人"
                )
            }

            let segments = try store.searchSegmentsBySpeaker(
                speakerQuery: speaker,
                textQuery: (query?.isEmpty == false) ? query : nil,
                sinceDay: sinceDay,
                limit: limit
            )
            if segments.isEmpty {
                let extra = (query?.isEmpty == false) ? " matching '\(query!)'" : ""
                return PiToolExecutionResult(
                    content: "No utterances found for speaker '\(speaker)'\(extra) in the last \(days) days.",
                    isError: false,
                    summary: "未找到 \(speaker) 的发言"
                )
            }

            // Enrich with meeting titles per day
            var summaryByDay: [String: [ConversationSummaryRecord]] = [:]
            var lines: [String] = []
            var citations: [String] = []
            var seenCites = Set<String>()

            for seg in segments {
                let daySums: [ConversationSummaryRecord]
                if let cached = summaryByDay[seg.day] {
                    daySums = cached
                } else {
                    daySums = (try? store.conversationSummaries(onDay: seg.day)) ?? []
                    summaryByDay[seg.day] = daySums
                }
                let matchedMeeting = daySums.first { seg.startMS >= $0.conversationStartMS && seg.startMS <= $0.conversationEndMS }
                let title = matchedMeeting?.title ?? "对话记录"
                let clock = DayTime.clockString(forMS: seg.startMS)
                let cite = "\(seg.day) \(DayTime.clockString(forMS: matchedMeeting?.conversationStartMS ?? seg.startMS)) \(title)"
                if citations.count < 4, seenCites.insert(cite).inserted {
                    citations.append(cite)
                }
                let label = seg.displaySpeaker ?? speaker
                lines.append("- [\(seg.day) \(clock) · 《\(title)》] \(label): \(seg.displayText)")
            }

            return PiToolExecutionResult(
                content: "Utterances by '\(speaker)' (\(segments.count) matches, newest first):\n" + lines.joined(separator: "\n"),
                isError: false,
                citations: citations,
                summary: "找到 \(speaker) 的 \(segments.count) 句发言"
            )
        } catch {
            return PiToolExecutionResult(content: "Speaker search failed: \(error.localizedDescription)", isError: true, summary: "按发言人检索失败")
        }
    }
}

// MARK: - 11. manage_notes

public struct PiManageNotesTool: PiAgentTool {
    private let store: Store?
    private let onStoreMutated: (@Sendable () -> Void)?

    public init(store: Store?, onStoreMutated: (@Sendable () -> Void)? = nil) {
        self.store = store
        self.onStoreMutated = onStoreMutated
    }

    public let name = "manage_notes"
    public let promptSnippet = "List, search, add, or delete quick notes and meeting annotations in Earpiece"
    public let promptGuidelines = [
        "Use manage_notes when the user asks to save a quick note, annotate a specific meeting, or search previous notes.",
    ]

    public var definition: LLMToolDefinition {
        LLMToolDefinition(
            name: name,
            description: "List, search, create, or delete Earpiece quick notes and meeting-anchored annotations.",
            parameters: [
                "type": .string("object"),
                "properties": .object([
                    "action": .object([
                        "type": .string("string"),
                        "enum": .array([.string("list"), .string("add"), .string("delete")]),
                        "description": .string("Note operation to perform."),
                    ]),
                    "day": .object([
                        "type": .string("string"),
                        "description": .string("Optional YYYY-MM-DD date (defaults to today for 'add', or filters by day for 'list')."),
                    ]),
                    "query": .object([
                        "type": .string("string"),
                        "description": .string("Optional keyword search for action='list'."),
                    ]),
                    "text": .object([
                        "type": .string("string"),
                        "description": .string("Note text for action='add'."),
                    ]),
                    "conversation_start_ms": .object([
                        "type": .string("integer"),
                        "description": .string("Optional meeting conversation_start_ms to attach the note to a specific meeting."),
                    ]),
                    "id": .object([
                        "type": .string("integer"),
                        "description": .string("Note ID for action='delete'."),
                    ]),
                    "limit": .object([
                        "type": .string("integer"),
                        "description": .string("Maximum notes to return for action='list' (default: 30)."),
                    ]),
                ]),
                "required": .array([.string("action")]),
            ]
        )
    }

    public func execute(arguments: [String: JSONValue]) async -> PiToolExecutionResult {
        guard !Task.isCancelled else { return .cancelled }
        guard let store else {
            return PiToolExecutionResult(content: "Earpiece store is unavailable.", isError: true, summary: "速记库不可用")
        }
        guard let action = arguments["action"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
            return PiToolExecutionResult(content: "Missing required parameter: action (list, add, delete).", isError: true, summary: "缺少 action 参数")
        }

        do {
            switch action {
            case "list":
                let query = arguments["query"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let day = arguments["day"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let limit = max(1, min(arguments["limit"]?.intValue ?? 30, 100))
                let notes: [NoteRecord]
                if !query.isEmpty {
                    notes = try store.searchNotes(matching: query, onDay: day.isEmpty ? nil : day, limit: limit)
                } else if !day.isEmpty {
                    notes = Array((try store.notes(onDay: day)).prefix(limit))
                } else {
                    notes = try store.searchNotes(matching: "", limit: limit)
                }
                if notes.isEmpty {
                    return PiToolExecutionResult(content: "No notes found.", isError: false, summary: "暂无速记")
                }
                let lines = notes.map { note -> String in
                    let clock = DayTime.clockString(forMS: note.createdMS)
                    let convTag = note.conversationStartMS.map { " | meeting=\($0)" } ?? ""
                    return "- id=\(note.id) [\(note.day) \(clock)\(convTag)] \(note.text)"
                }
                return PiToolExecutionResult(
                    content: "Earpiece Notes (\(notes.count)):\n" + lines.joined(separator: "\n"),
                    isError: false,
                    summary: "找到 \(notes.count) 条速记"
                )

            case "add":
                guard let text = arguments["text"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !text.isEmpty else {
                    return PiToolExecutionResult(content: "Missing required parameter: text.", isError: true, summary: "缺少速记内容")
                }
                let convStartMS = arguments["conversation_start_ms"]?.exactInt64
                let dayArg = arguments["day"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                let resolvedDay: String
                if let dayArg, !dayArg.isEmpty {
                    resolvedDay = dayArg
                } else if let convStartMS {
                    resolvedDay = DayTime.dayKey(forMS: convStartMS)
                } else {
                    resolvedDay = DayTime.dayKey(for: Date())
                }
                var record = NoteRecord(
                    createdMS: DayTime.nowMS(),
                    day: resolvedDay,
                    text: text,
                    conversationStartMS: convStartMS
                )
                try store.transaction {
                    try Task.checkCancellation()
                    try store.insertNote(&record)
                }
                onStoreMutated?()
                StorageLayout.postStoreDidMutate()
                return PiToolExecutionResult(
                    content: "Saved note id=\(record.id) on \(record.day): \(record.text)",
                    isError: false,
                    summary: "已保存速记 #\(record.id)"
                )

            case "delete":
                guard let id = arguments["id"]?.exactInt64 else {
                    return PiToolExecutionResult(content: "Missing required integer parameter: id.", isError: true, summary: "缺少速记 ID")
                }
                try store.transaction {
                    try Task.checkCancellation()
                    try store.deleteNote(id: id)
                }
                onStoreMutated?()
                StorageLayout.postStoreDidMutate()
                return PiToolExecutionResult(content: "Deleted note id=\(id).", isError: false, summary: "已删除速记 #\(id)")

            default:
                return PiToolExecutionResult(content: "Unsupported action '\(action)'. Allowed: list, add, delete.", isError: true, summary: "不支持的速记操作")
            }
        } catch {
            return PiToolExecutionResult(content: "Note operation failed: \(error.localizedDescription)", isError: true, summary: "速记操作失败")
        }
    }
}

// MARK: - 12. update_meeting_summary

public struct PiUpdateMeetingSummaryTool: PiAgentTool {
    private let store: Store?
    private let onStoreMutated: (@Sendable () -> Void)?

    public init(store: Store?, onStoreMutated: (@Sendable () -> Void)? = nil) {
        self.store = store
        self.onStoreMutated = onStoreMutated
    }

    public let name = "update_meeting_summary"
    public let promptSnippet = "Rename a meeting, edit its summary/key points, or batch-fix ASR typos in its summary and transcript"
    public let promptGuidelines = [
        "Use update_meeting_summary when the user asks to rename a meeting, edit its summary/key points, or fix misheard proper nouns (e.g. ASR homophones) in a meeting.",
    ]

    public var definition: LLMToolDefinition {
        LLMToolDefinition(
            name: name,
            description: "Update a recorded meeting's title, summary, key points, or apply batch find-and-replace corrections across the summary, action items, and optionally transcript segments.",
            parameters: [
                "type": .string("object"),
                "properties": .object([
                    "day": .object([
                        "type": .string("string"),
                        "description": .string("Meeting date in YYYY-MM-DD format."),
                    ]),
                    "conversation_start_ms": .object([
                        "type": .string("integer"),
                        "description": .string("Optional conversation_start_ms (if omitted, selects the latest meeting on that day)."),
                    ]),
                    "title": .object([
                        "type": .string("string"),
                        "description": .string("New meeting title."),
                    ]),
                    "summary": .object([
                        "type": .string("string"),
                        "description": .string("New summary paragraph."),
                    ]),
                    "key_points": .object([
                        "type": .string("array"),
                        "items": .object(["type": .string("string")]),
                        "description": .string("Replacement array of key points."),
                    ]),
                    "replacements": .object([
                        "type": .string("array"),
                        "description": .string("Batch find-and-replace pairs applied to title, summary, key points, and action items (e.g. [{\"find\":\"零机\",\"replace\":\"灵机\"}])."),
                        "items": .object([
                            "type": .string("object"),
                            "properties": .object([
                                "find": .object(["type": .string("string")]),
                                "replace": .object(["type": .string("string")]),
                            ]),
                            "required": .array([.string("find"), .string("replace")]),
                        ]),
                    ]),
                    "fix_transcript": .object([
                        "type": .string("boolean"),
                        "description": .string("When true and 'replacements' is provided, also applies replacements to matching transcript segments' refinedText for this meeting."),
                    ]),
                ]),
                "required": .array([.string("day")]),
            ]
        )
    }

    public func execute(arguments: [String: JSONValue]) async -> PiToolExecutionResult {
        guard !Task.isCancelled else { return .cancelled }
        guard let store else {
            return PiToolExecutionResult(content: "Earpiece store is unavailable.", isError: true, summary: "会议库不可用")
        }
        guard let day = arguments["day"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !day.isEmpty else {
            return PiToolExecutionResult(content: "Missing required parameter: day (YYYY-MM-DD).", isError: true, summary: "缺少 day 参数")
        }

        let targetStartMS = arguments["conversation_start_ms"]?.exactInt64
        guard arguments["conversation_start_ms"] == nil || targetStartMS != nil else {
            return PiToolExecutionResult(content: "Invalid conversation_start_ms.", isError: true, summary: "会议开始时间无效")
        }
        let newTitle = arguments["title"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let newSummary = arguments["summary"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let newKeyPoints = arguments["key_points"]?.arrayValue?.compactMap(\.stringValue).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let fixTranscript = arguments["fix_transcript"]?.boolValue ?? false

        var replacements: [(find: String, replace: String)] = []
        if let rawReps = arguments["replacements"]?.arrayValue {
            for item in rawReps {
                guard let obj = item.objectValue,
                      let find = obj["find"]?.stringValue, !find.isEmpty,
                      let replace = obj["replace"]?.stringValue else { continue }
                replacements.append((find, replace))
            }
        }

        guard newTitle != nil || newSummary != nil || newKeyPoints != nil || !replacements.isEmpty else {
            return PiToolExecutionResult(
                content: "Provide at least one field to update: title, summary, key_points, or replacements.",
                isError: true,
                summary: "未指定要修改的字段"
            )
        }

        do {
            var edited: ConversationSummaryRecord?
            var updatedSegments = 0
            try store.transaction {
                try Task.checkCancellation()
                let meetings = try PiMeeting.load(day: day, store: store)
                guard let meeting = meetings.last(where: { targetStartMS == nil || $0.startMS == targetStartMS }) else { return }
                var record = meeting.summary ?? ConversationSummaryRecord(
                    day: day,
                    conversationStartMS: meeting.startMS,
                    conversationEndMS: meeting.segments.map(\.endMS).max() ?? meeting.startMS,
                    title: "对话纪要",
                    summary: "",
                    keyPoints: [],
                    actionItems: [],
                    model: "agent-edit"
                )

                if let newTitle, !newTitle.isEmpty { record.title = newTitle }
                if let newSummary { record.summary = newSummary }
                if let newKeyPoints { record.keyPoints = newKeyPoints }

                func applyReplacements(_ text: String) -> String {
                    var out = text
                    for rep in replacements {
                        out = out.replacingOccurrences(of: rep.find, with: rep.replace)
                    }
                    return out
                }

                if !replacements.isEmpty {
                    record.title = applyReplacements(record.title)
                    record.summary = applyReplacements(record.summary)
                    record.keyPoints = record.keyPoints.map(applyReplacements)
                    for idx in record.actionItems.indices {
                        record.actionItems[idx].task = applyReplacements(record.actionItems[idx].task)
                        record.actionItems[idx].owner = applyReplacements(record.actionItems[idx].owner)
                    }
                }
                record.updatedMS = DayTime.nowMS()
                try Task.checkCancellation()
                try store.upsertConversationSummary(record)

                if fixTranscript && !replacements.isEmpty {
                    for seg in meeting.segments where seg.startMS <= record.conversationEndMS {
                        let current = seg.displayText
                        let replaced = applyReplacements(current)
                        if replaced != current {
                            try Task.checkCancellation()
                            try store.updateSegmentRefinement(segmentID: seg.id, refinedText: replaced, model: "agent-edit")
                            updatedSegments += 1
                        }
                    }
                }

                try Task.checkCancellation()
                edited = record
            }
            guard let record = edited else {
                let selector = targetStartMS.map { " at conversation_start_ms=\($0)" } ?? ""
                return PiToolExecutionResult(
                    content: "No recorded meeting found on \(day)\(selector).",
                    isError: true, summary: "未找到指定会议"
                )
            }
            onStoreMutated?()
            StorageLayout.postStoreDidMutate()

            let clock = DayTime.clockString(forMS: record.conversationStartMS)
            let citation = "\(day) \(clock) \(record.title)"
            var detail = "Updated meeting summary on \(day) (\(clock)): 《\(record.title)》"
            if updatedSegments > 0 {
                detail += " and fixed \(updatedSegments) transcript segment(s)."
            }
            return PiToolExecutionResult(
                content: detail,
                isError: false,
                citations: [citation],
                summary: "已更新《\(record.title.prefix(16))》"
            )
        } catch {
            return PiToolExecutionResult(content: "Failed to update meeting summary: \(error.localizedDescription)", isError: true, summary: "更新纪要失败")
        }
    }
}

// MARK: - 13. calendar (macOS EventKit)

#if os(macOS)
public struct PiCalendarTool: PiAgentTool {
    public init() {}

    public let name = "calendar"
    public let promptSnippet = "Check macOS Calendar schedule/availability or create a new calendar event"
    public let promptGuidelines = [
        "Use calendar to check the user's schedule/free slots or create calendar events when requested.",
    ]

    public var definition: LLMToolDefinition {
        LLMToolDefinition(
            name: name,
            description: "Inspect macOS Calendar events (check schedule and availability) or create a new calendar event via local EventKit.",
            parameters: [
                "type": .string("object"),
                "properties": .object([
                    "action": .object([
                        "type": .string("string"),
                        "enum": .array([.string("list"), .string("create")]),
                        "description": .string("Calendar operation: 'list' events/availability, or 'create' a new event."),
                    ]),
                    "day": .object([
                        "type": .string("string"),
                        "description": .string("Start date in YYYY-MM-DD format (defaults to today)."),
                    ]),
                    "end_day": .object([
                        "type": .string("string"),
                        "description": .string("Optional inclusive end date in YYYY-MM-DD format for action='list' (max 14 days span)."),
                    ]),
                    "title": .object([
                        "type": .string("string"),
                        "description": .string("Event title (required for action='create')."),
                    ]),
                    "start_time": .object([
                        "type": .string("string"),
                        "description": .string("Start time in HH:mm 24-hour format (required for action='create', e.g. '15:00')."),
                    ]),
                    "end_time": .object([
                        "type": .string("string"),
                        "description": .string("Optional end time in HH:mm 24-hour format (overrides duration_minutes)."),
                    ]),
                    "duration_minutes": .object([
                        "type": .string("integer"),
                        "description": .string("Event duration in minutes for action='create' (default: 30)."),
                    ]),
                    "location": .object([
                        "type": .string("string"),
                        "description": .string("Optional meeting location or video link."),
                    ]),
                    "notes": .object([
                        "type": .string("string"),
                        "description": .string("Optional event notes or agenda."),
                    ]),
                ]),
                "required": .array([.string("action")]),
            ]
        )
    }

    public func execute(arguments: [String: JSONValue]) async -> PiToolExecutionResult {
        guard !Task.isCancelled else { return .cancelled }
        guard let action = arguments["action"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
            return PiToolExecutionResult(content: "Missing required parameter: action (list, create).", isError: true, summary: "缺少 action 参数")
        }

        let eventStore = EKEventStore()
        let granted = await ensureCalendarAccess(store: eventStore)
        guard !Task.isCancelled else { return .cancelled }
        guard granted else {
            return PiToolExecutionResult(
                content: "macOS Calendar permission is not granted. Enable Calendar access for Earpiece in System Settings > Privacy & Security > Calendars.",
                isError: true,
                summary: "未授权系统日历"
            )
        }

        let todayStr = DayTime.dayKey(for: Date())
        let dayStr = (arguments["day"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? todayStr

        switch action {
        case "list":
            guard let startDate = parseDay(dayStr) else {
                return PiToolExecutionResult(content: "Invalid day '\(dayStr)'. Expected YYYY-MM-DD.", isError: true, summary: "日期格式错误")
            }
            let endDayStr = (arguments["end_day"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? dayStr
            guard let endStart = parseDay(endDayStr) else {
                return PiToolExecutionResult(content: "Invalid end_day '\(endDayStr)'. Expected YYYY-MM-DD.", isError: true, summary: "结束日期格式错误")
            }
            let cal = Calendar.current
            let clampedEndStart = min(endStart, cal.date(byAdding: .day, value: 13, to: startDate) ?? endStart)
            let rangeEnd = cal.date(byAdding: .day, value: 1, to: max(startDate, clampedEndStart)) ?? startDate.addingTimeInterval(86400)

            let predicate = eventStore.predicateForEvents(withStart: startDate, end: rangeEnd, calendars: nil)
            let events = eventStore.events(matching: predicate)
                .filter { $0.status != .canceled }
                .sorted { $0.startDate < $1.startDate }

            if events.isEmpty {
                let spanLabel = dayStr == endDayStr ? dayStr : "\(dayStr) ~ \(endDayStr)"
                return PiToolExecutionResult(
                    content: "No calendar events scheduled on \(spanLabel) (completely free).",
                    isError: false,
                    summary: "\(spanLabel) 无日程"
                )
            }

            let timeFmt = DateFormatter()
            timeFmt.dateFormat = "HH:mm"
            timeFmt.locale = Locale(identifier: "en_US_POSIX")
            var lines: [String] = []
            for ev in events {
                let evDay = DayTime.dayKey(for: ev.startDate)
                let rangeText = ev.isAllDay ? "全天" : "\(timeFmt.string(from: ev.startDate))–\(timeFmt.string(from: ev.endDate))"
                let title = (ev.title ?? "(无标题)").trimmingCharacters(in: .whitespacesAndNewlines)
                let attendees = (ev.attendees ?? []).compactMap { p -> String? in
                    guard !p.isCurrentUser else { return nil }
                    let n = p.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    return n.isEmpty ? nil : n
                }
                let attendeeStr = attendees.isEmpty ? "" : " | 参会人: \(attendees.prefix(8).joined(separator: "、"))"
                let locStr = (ev.location?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : " | 地点: \($0)" } ?? ""
                lines.append("- [\(evDay) \(rangeText)] \(title)\(attendeeStr)\(locStr)")
            }
            return PiToolExecutionResult(
                content: "Calendar events (\(events.count)):\n" + lines.joined(separator: "\n"),
                isError: false,
                summary: "查到 \(events.count) 条日历日程"
            )

        case "create":
            guard let title = arguments["title"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !title.isEmpty else {
                return PiToolExecutionResult(content: "Missing required parameter: title.", isError: true, summary: "缺少日程标题")
            }
            guard let startTimeStr = arguments["start_time"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let startDate = parseDayAndTime(day: dayStr, time: startTimeStr) else {
                return PiToolExecutionResult(content: "Missing or invalid start_time (expected HH:mm) or day (YYYY-MM-DD).", isError: true, summary: "开始时间格式错误")
            }
            let endDate: Date
            if let endTimeStr = arguments["end_time"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
               !endTimeStr.isEmpty,
               let parsedEnd = parseDayAndTime(day: dayStr, time: endTimeStr),
               parsedEnd > startDate {
                endDate = parsedEnd
            } else {
                let mins = max(5, min(arguments["duration_minutes"]?.intValue ?? 30, 720))
                endDate = startDate.addingTimeInterval(TimeInterval(mins * 60))
            }

            guard let targetCal = eventStore.defaultCalendarForNewEvents else {
                return PiToolExecutionResult(content: "No writable default calendar found in macOS Calendar.", isError: true, summary: "无可用写入日历")
            }
            let event = EKEvent(eventStore: eventStore)
            event.calendar = targetCal
            event.title = title
            event.startDate = startDate
            event.endDate = endDate
            if let loc = arguments["location"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !loc.isEmpty {
                event.location = loc
            }
            if let notes = arguments["notes"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !notes.isEmpty {
                event.notes = notes
            }
            do {
                guard !Task.isCancelled else { return .cancelled }
                try eventStore.save(event, span: .thisEvent, commit: true)
                let tf = DateFormatter()
                tf.dateFormat = "HH:mm"
                tf.locale = Locale(identifier: "en_US_POSIX")
                return PiToolExecutionResult(
                    content: "Created calendar event '\(title)' on \(dayStr) \(tf.string(from: startDate))–\(tf.string(from: endDate)) in calendar '\(targetCal.title)'.",
                    isError: false,
                    summary: "已建日程 \(dayStr) \(tf.string(from: startDate))"
                )
            } catch {
                return PiToolExecutionResult(content: "Failed to save calendar event: \(error.localizedDescription)", isError: true, summary: "创建日程失败")
            }

        default:
            return PiToolExecutionResult(content: "Unsupported action '\(action)'. Allowed: list, create.", isError: true, summary: "不支持的日历操作")
        }
    }

    private func ensureCalendarAccess(store: EKEventStore) async -> Bool {
        let status = EKEventStore.authorizationStatus(for: .event)
        if status == .fullAccess || status == .authorized { return true }
        if status == .denied || status == .restricted { return false }
        return (try? await store.requestFullAccessToEvents()) ?? false
    }

    private func parseDay(_ day: String) -> Date? {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        return f.date(from: day)
    }

    private func parseDayAndTime(day: String, time: String) -> Date? {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        return f.date(from: "\(day) \(time)")
    }
}

// MARK: - 14. schedule_reminder (macOS EventKit Reminders)

public struct PiScheduleReminderTool: PiAgentTool {
    public init() {}

    public let name = "schedule_reminder"
    public let promptSnippet = "List, schedule, or complete Apple Reminders"
    public let promptGuidelines = [
        "Use schedule_reminder when the user wants a timed alarm/notification reminder in Apple Reminders, as opposed to Earpiece's internal Todo List.",
    ]

    public var definition: LLMToolDefinition {
        LLMToolDefinition(
            name: name,
            description: "Manage Apple Reminders via local EventKit. Actions: list, add, complete.",
            parameters: [
                "type": .string("object"),
                "properties": .object([
                    "action": .object([
                        "type": .string("string"),
                        "enum": .array([.string("list"), .string("add"), .string("complete")]),
                        "description": .string("Reminder operation: 'list' open reminders, 'add' a new reminder, or 'complete' by id."),
                    ]),
                    "title": .object([
                        "type": .string("string"),
                        "description": .string("Reminder title (required for action='add')."),
                    ]),
                    "due_at": .object([
                        "type": .string("string"),
                        "description": .string("Optional alarm time in 'YYYY-MM-DD HH:mm' local time format (e.g. '2026-12-30 10:00')."),
                    ]),
                    "notes": .object([
                        "type": .string("string"),
                        "description": .string("Optional reminder notes."),
                    ]),
                    "priority": .object([
                        "type": .string("string"),
                        "enum": .array([.string("high"), .string("medium"), .string("low")]),
                        "description": .string("Optional priority."),
                    ]),
                    "id": .object([
                        "type": .string("string"),
                        "description": .string("Reminder calendarItemIdentifier (returned by action='list') for action='complete'."),
                    ]),
                ]),
                "required": .array([.string("action")]),
            ]
        )
    }

    public func execute(arguments: [String: JSONValue]) async -> PiToolExecutionResult {
        guard !Task.isCancelled else { return .cancelled }
        guard let action = arguments["action"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
            return PiToolExecutionResult(content: "Missing required parameter: action (list, add, complete).", isError: true, summary: "缺少 action 参数")
        }

        let eventStore = EKEventStore()
        let granted = await ensureRemindersAccess(store: eventStore)
        guard !Task.isCancelled else { return .cancelled }
        guard granted else {
            return PiToolExecutionResult(
                content: "macOS Reminders permission is not granted. Enable Reminders access for Earpiece in System Settings > Privacy & Security > Reminders.",
                isError: true,
                summary: "未授权系统提醒事项"
            )
        }

        switch action {
        case "list":
            let predicate = eventStore.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: nil)
            let reminders: [EKReminder] = await withCheckedContinuation { cont in
                eventStore.fetchReminders(matching: predicate) { list in
                    cont.resume(returning: list ?? [])
                }
            }
            if reminders.isEmpty {
                return PiToolExecutionResult(content: "No incomplete Apple Reminders found.", isError: false, summary: "暂无系统提醒")
            }
            let fmt = DateFormatter()
            fmt.dateFormat = "yyyy-MM-dd HH:mm"
            fmt.locale = Locale(identifier: "en_US_POSIX")
            let lines = reminders.prefix(40).map { r -> String in
                let title = (r.title ?? "(无标题)").trimmingCharacters(in: .whitespacesAndNewlines)
                let dueStr = r.dueDateComponents?.date.map { " | 提醒: \(fmt.string(from: $0))" } ?? ""
                return "- id=\(r.calendarItemIdentifier) | \(title)\(dueStr)"
            }
            return PiToolExecutionResult(
                content: "Incomplete Apple Reminders (\(reminders.count)):\n" + lines.joined(separator: "\n"),
                isError: false,
                summary: "查到 \(reminders.count) 条系统提醒"
            )

        case "add":
            guard let title = arguments["title"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !title.isEmpty else {
                return PiToolExecutionResult(content: "Missing required parameter: title.", isError: true, summary: "缺少提醒标题")
            }
            guard let targetList = eventStore.defaultCalendarForNewReminders() else {
                return PiToolExecutionResult(content: "No default Apple Reminders list available.", isError: true, summary: "无默认提醒列表")
            }
            let reminder = EKReminder(eventStore: eventStore)
            reminder.calendar = targetList
            reminder.title = title
            if let notes = arguments["notes"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !notes.isEmpty {
                reminder.notes = notes
            }
            if let prio = arguments["priority"]?.stringValue?.lowercased() {
                switch prio {
                case "high": reminder.priority = 1
                case "medium": reminder.priority = 5
                case "low": reminder.priority = 9
                default: break
                }
            }
            var dueNote = ""
            if let dueRaw = arguments["due_at"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !dueRaw.isEmpty {
                guard let dueDate = parseDueDate(dueRaw) else {
                    return PiToolExecutionResult(content: "Invalid due_at '\(dueRaw)'. Expected 'YYYY-MM-DD HH:mm'.", isError: true, summary: "提醒时间格式错误")
                }
                reminder.dueDateComponents = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: dueDate)
                reminder.addAlarm(EKAlarm(absoluteDate: dueDate))
                dueNote = " at \(dueRaw)"
            }
            do {
                guard !Task.isCancelled else { return .cancelled }
                try eventStore.save(reminder, commit: true)
                return PiToolExecutionResult(
                    content: "Created Apple Reminder '\(title)'\(dueNote) in list '\(targetList.title)' (id=\(reminder.calendarItemIdentifier)).",
                    isError: false,
                    summary: "已建系统提醒\(dueNote.isEmpty ? "" : dueNote)"
                )
            } catch {
                return PiToolExecutionResult(content: "Failed to save reminder: \(error.localizedDescription)", isError: true, summary: "创建提醒失败")
            }

        case "complete":
            guard let id = arguments["id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else {
                return PiToolExecutionResult(content: "Missing required parameter: id.", isError: true, summary: "缺少提醒 ID")
            }
            guard let reminder = eventStore.calendarItem(withIdentifier: id) as? EKReminder else {
                return PiToolExecutionResult(content: "Reminder not found for id='\(id)'.", isError: true, summary: "未找到对应提醒")
            }
            reminder.isCompleted = true
            do {
                guard !Task.isCancelled else { return .cancelled }
                try eventStore.save(reminder, commit: true)
                return PiToolExecutionResult(content: "Completed Apple Reminder '\(reminder.title ?? id)'.", isError: false, summary: "已完成系统提醒")
            } catch {
                return PiToolExecutionResult(content: "Failed to complete reminder: \(error.localizedDescription)", isError: true, summary: "完成提醒失败")
            }

        default:
            return PiToolExecutionResult(content: "Unsupported action '\(action)'. Allowed: list, add, complete.", isError: true, summary: "不支持的提醒操作")
        }
    }

    private func ensureRemindersAccess(store: EKEventStore) async -> Bool {
        let status = EKEventStore.authorizationStatus(for: .reminder)
        if status == .fullAccess || status == .authorized { return true }
        if status == .denied || status == .restricted { return false }
        return (try? await store.requestFullAccessToReminders()) ?? false
    }

    private func parseDueDate(_ raw: String) -> Date? {
        let fmts = ["yyyy-MM-dd HH:mm", "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd"]
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        for pattern in fmts {
            f.dateFormat = pattern
            if let d = f.date(from: raw) { return d }
        }
        return ISO8601DateFormatter().date(from: raw)
    }
}
#endif

// MARK: - 17. cloud_docs (Feishu / Tencent Docs Live Fetch & Search)

public struct PiCloudDocsTool: PiAgentTool {
    private let cloudDocs: CloudDocsSyncManager

    public init(cloudDocs: CloudDocsSyncManager) {
        self.cloudDocs = cloudDocs
    }

    public let name = "cloud_docs"
    public let promptSnippet = "Fetch or search Feishu (Lark) and Tencent Docs links/documents and cache them locally"
    public let promptGuidelines = [
        "Use cloud_docs(action='fetch_url', url='...') when the user pastes a Feishu or Tencent Docs URL.",
        "Use cloud_docs(action='search', query='...') to search connected Feishu or Tencent Docs cloud workspaces.",
    ]

    public var definition: LLMToolDefinition {
        LLMToolDefinition(
            name: name,
            description: "Read, search, or list cached Feishu (Lark) and Tencent Docs documents.",
            parameters: [
                "type": .string("object"),
                "properties": .object([
                    "action": .object([
                        "type": .string("string"),
                        "enum": .array([.string("fetch_url"), .string("search"), .string("list_cached")]),
                        "description": .string("Operation to perform."),
                    ]),
                    "url": .object([
                        "type": .string("string"),
                        "description": .string("Feishu or Tencent Docs URL to fetch (for fetch_url)."),
                    ]),
                    "query": .object([
                        "type": .string("string"),
                        "description": .string("Search keywords (for search)."),
                    ]),
                ]),
                "required": .array([.string("action")]),
            ]
        )
    }

    public func execute(arguments: [String: JSONValue]) async -> PiToolExecutionResult {
        let action = (arguments["action"]?.stringValue ?? "").lowercased()
        switch action {
        case "fetch_url":
            guard let rawURL = arguments["url"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let link = CloudDocURLParser.parse(urlString: rawURL) else {
                return PiToolExecutionResult(content: "Invalid or unsupported Feishu/Tencent Docs URL.", isError: true, summary: "无效的云文档链接")
            }
            do {
                let record = try await cloudDocs.pullLink(link)
                let fileURL = await cloudDocs.cachedFileURL(for: record)
                let text = (try? String(contentsOf: fileURL, encoding: .utf8)) ?? ""
                return PiToolExecutionResult(
                    content: "Pulled [\(record.platform.displayName)] \(record.title) (\(record.sourceURL)):\n\n\(text.prefix(4000))",
                    isError: false,
                    citations: [record.relativePath + ":1"],
                    summary: "已拉取 \(record.title)"
                )
            } catch {
                return PiToolExecutionResult(content: "Failed to fetch cloud doc: \(error.localizedDescription)", isError: true, summary: "云文档拉取失败")
            }

        case "search":
            guard let query = arguments["query"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !query.isEmpty else {
                return PiToolExecutionResult(content: "Missing query.", isError: true, summary: "缺少搜索关键词")
            }
            let hits = await cloudDocs.searchRemote(query: query, limitPerPlatform: 5)
            guard !hits.isEmpty else {
                return PiToolExecutionResult(content: "No matching Feishu or Tencent Docs found for '\(query)'.", isError: false, summary: "未搜到云文档")
            }
            let lines = hits.map { "- [\($0.platform.displayName)] \($0.title) (\($0.url))" }
            return PiToolExecutionResult(
                content: "Found \(hits.count) cloud document(s):\n" + lines.joined(separator: "\n"),
                isError: false,
                summary: "找到 \(hits.count) 篇云文档"
            )

        case "list_cached":
            let records = await cloudDocs.allCachedRecords()
            if records.isEmpty {
                return PiToolExecutionResult(content: "No cached Feishu or Tencent Docs yet.", isError: false, summary: "暂无已缓存云文档")
            }
            let lines = records.prefix(30).map { "- [\($0.platform.displayName)] \($0.title) -> \($0.relativePath) (\($0.sourceURL))" }
            return PiToolExecutionResult(
                content: "Cached cloud documents (\(records.count)):\n" + lines.joined(separator: "\n"),
                isError: false,
                summary: "共 \(records.count) 篇已缓存云文档"
            )

        default:
            return PiToolExecutionResult(content: "Unsupported action '\(action)'. Allowed: fetch_url, search, list_cached.", isError: true, summary: "不支持的操作")
        }
    }
}
