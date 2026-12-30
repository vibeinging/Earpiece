import Foundation

/// A readable speaker-turn paragraph assembled from one or more consecutive `SegmentRecord`s
/// spoken by the same person, while keeping every underlying millisecond-accurate segment intact
/// for audio seeking, karaoke highlighting, and speaker tagging.
public struct TranscriptSpeakerTurn: Equatable, Sendable, Identifiable {
    public var id: Int64 { primarySegment.id }
    public var segments: [SegmentRecord]
    /// Brief listener acknowledgments (e.g. "嗯", "挺好的", "OK") uttered by another speaker while
    /// this speaker held the floor, preserved as non-disruptive inline chips rather than breaking
    /// the paragraph into multiple rows.
    public var backchannels: [SegmentRecord]

    public var primarySegment: SegmentRecord { segments[0] }
    public var startMS: Int64 { segments.first?.startMS ?? 0 }
    public var endMS: Int64 { segments.map(\.endMS).max() ?? startMS }
    public var displaySpeaker: String? { primarySegment.displaySpeaker }
    public var isSelf: Bool {
        primarySegment.speakerID == "spk_self" || primarySegment.displaySpeaker == "我"
    }

    public var joinedDisplayText: String {
        TranscriptTurnGrouper.joinParagraphSentences(segments.map(\.displayText))
    }

    public var joinedTranslatedText: String? {
        let parts = segments.compactMap { seg -> String? in
            let t = seg.translatedText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return t.isEmpty ? nil : t
        }
        guard !parts.isEmpty else { return nil }
        return TranscriptTurnGrouper.joinParagraphSentences(parts)
    }

    public init(segments: [SegmentRecord], backchannels: [SegmentRecord] = []) {
        self.segments = segments
        self.backchannels = backchannels
    }
}

/// Industry-standard multi-layer utterance coalescing & speaker-turn grouping (Feishu Minutes /
/// Otter.ai / Granola pattern): bridges brief pauses & incomplete clauses, absorbs mid-monologue
/// backchannels without swallowing direct Q&A answers, enforces ~40s soft paragraph breaks, and
/// coalesces live streaming drafts inline on the active speaker bubble.
public enum TranscriptTurnGrouper {
    private static let terminalPunctuation: Set<Character> = ["。", "？", "！", ".", "?", "!"]
    private static let strongTerminal: Set<Character> = ["？", "！", "?", "!"]

    private static let cjkIncompleteSuffixes: [String] = [
        "就是说", "比如说", "哪一个", "某一个", "相当于",
        "那个", "这个", "就是", "然后", "因为", "所以", "但是", "不过", "而且",
        "或者", "如果", "的话", "觉得", "感觉", "说明", "比如", "以及", "关于",
        "针对", "对于", "咱们", "我们", "他们", "它的", "他的", "她的", "这种", "那种",
    ]

    private static let englishIncompleteEndings: Set<String> = [
        "and", "but", "so", "because", "or", "if", "that", "which",
        "to", "of", "in", "on", "for", "with", "the", "a", "an", "like",
    ]

    private static let continuationPrefixes: [String] = [
        "就是说", "然后", "所以", "但是", "不过", "而且", "因为",
        "另外", "还有", "以及", "或者", "并且",
    ]

    private static let backchannelTokens: Set<String> = [
        // Chinese listener acknowledgments
        "嗯", "嗯嗯", "嗯好", "嗯好的", "啊", "哦", "噢",
        "对", "对对", "对的", "是的", "是",
        "好", "好的", "好嘞", "行", "行好", "行的", "可以",
        "明白", "懂了", "了解", "收到", "没事", "没事儿",
        "挺好", "挺好的", "没错", "确实",
        // English listener acknowledgments
        "ok", "okay", "yeah", "yep", "yes", "uhhuh", "mhm", "mm", "right", "sure", "gotit",
    ]

    /// True when the spoken text ends on a dangling connector, demonstrative, or incomplete clause
    /// (even if the ASR engine appended a trailing period at a hesitation pause).
    public static func isIncompleteClauseEnding(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if let last = trimmed.last, strongTerminal.contains(last) {
            return false
        }
        let spoken = TranscriptText.spokenText(trimmed)
        guard !spoken.isEmpty else { return false }
        for suffix in cjkIncompleteSuffixes where spoken.hasSuffix(suffix) {
            return true
        }
        let words = trimmed.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        if let lastWord = words.last, lastWord.unicodeScalars.allSatisfy(\.isASCII),
           englishIncompleteEndings.contains(lastWord) {
            return true
        }
        return false
    }

    /// True when the segment begins with a continuation conjunction ("然后", "所以", "但是", etc.).
    public static func hasContinuationOpening(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return continuationPrefixes.contains { trimmed.hasPrefix($0) }
    }

    /// Classifies brief, non-interrogative listener acknowledgments ("嗯", "啊", "挺好的", "OK").
    public static func isBackchannelText(_ text: String, durationMS: Int64) -> Bool {
        guard durationMS <= 1_800 else { return false }
        if text.contains("？") || text.contains("?") { return false }
        let spoken = TranscriptText.spokenText(text).lowercased()
        guard !spoken.isEmpty, spoken.count <= 8 else { return false }
        return backchannelTokens.contains(spoken)
    }

    /// Joins two fragments that belong to the same spoken sentence (downgrading mid-sentence
    /// periods to commas for CJK or ", " for English).
    public static func joinClauseFragments(_ lhs: String, _ rhs: String) -> String {
        let left = lhs.trimmingCharacters(in: .whitespacesAndNewlines)
        let right = rhs.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !left.isEmpty else { return right }
        guard !right.isEmpty else { return left }
        let leftIsCJK = left.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }
        switch left.last {
        case "。":
            return String(left.dropLast()) + "，" + right
        case ".":
            return String(left.dropLast()) + (leftIsCJK ? "，" : ", ") + right
        case "，", "、":
            return left + right
        case ",":
            return left + " " + right
        default:
            return left + (leftIsCJK ? "，" : " ") + right
        }
    }

    /// Separator inserted between `previous` and the next sentence inside a flowing paragraph.
    public static func paragraphJoinPrefix(after previous: String) -> String {
        let trimmed = previous.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = trimmed.last else { return "" }
        if ["。", "？", "！", "，", "、", "；", "："].contains(last) {
            return ""
        }
        if [".", "?", "!", ",", ";", ":"].contains(last) {
            return " "
        }
        let isCJK = trimmed.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }
        return isCJK ? "，" : " "
    }

    /// Joins a sequence of sentences into a clean flowing paragraph, turning trailing periods on
    /// dangling clauses into commas while preserving terminal punctuation on complete sentences.
    public static func joinParagraphSentences(_ sentences: [String]) -> String {
        var result = ""
        for raw in sentences {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if result.isEmpty {
                result = trimmed
                continue
            }
            if isIncompleteClauseEnding(result) {
                result = joinClauseFragments(result, trimmed)
            } else {
                result += paragraphJoinPrefix(after: result) + trimmed
            }
        }
        return result
    }

    public static func sameSpeaker(_ a: SegmentRecord, _ b: SegmentRecord) -> Bool {
        if let idA = a.speakerID, let idB = b.speakerID {
            return idA == idB
        }
        if a.speakerID != nil || b.speakerID != nil {
            if let nameA = a.displaySpeaker, let nameB = b.displaySpeaker {
                return nameA == nameB
            }
            return false
        }
        if let nameA = a.displaySpeaker, let nameB = b.displaySpeaker {
            return nameA == nameB
        }
        if a.displaySpeaker != nil || b.displaySpeaker != nil {
            return false
        }
        return a.suggestedSpeaker == b.suggestedSpeaker
    }

    /// Groups chronological `SegmentRecord`s into readable `TranscriptSpeakerTurn` paragraphs,
    /// absorbing overlapping or sandwiched listener backchannels without swallowing direct answers
    /// to questions.
    public static func groupSegments(
        _ segments: [SegmentRecord],
        maxPauseMS: Int64 = 6_500,
        maxTurnDurationMS: Int64 = 40_000,
        maxTurnChars: Int = 260
    ) -> [TranscriptSpeakerTurn] {
        guard !segments.isEmpty else { return [] }
        var turns: [TranscriptSpeakerTurn] = []
        turns.reserveCapacity(segments.count)

        for index in segments.indices {
            let seg = segments[index]

            if let last = turns.last, !sameSpeaker(last.primarySegment, seg) {
                let dur = max(0, seg.endMS - seg.startMS)
                if isBackchannelText(seg.displayText, durationMS: dur) {
                    let lastText = last.segments.last?.displayText.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let lastEndedWithQuestion = (lastText.last == "？" || lastText.last == "?")
                    let isDirectAnswer = lastEndedWithQuestion && seg.startMS >= last.endMS - 350

                    if !isDirectAnswer {
                        let overlapsLast = seg.startMS <= last.endMS + 350 && seg.endMS <= last.endMS + 900
                        let sandwichedBeforeResume: Bool = {
                            var lookahead = index + 1
                            var skippedBackchannels = 1
                            while lookahead < segments.count && skippedBackchannels <= 2 {
                                let candidate = segments[lookahead]
                                if sameSpeaker(last.primarySegment, candidate) {
                                    return candidate.startMS - last.endMS <= maxPauseMS
                                }
                                let candDur = max(0, candidate.endMS - candidate.startMS)
                                guard isBackchannelText(candidate.displayText, durationMS: candDur) else {
                                    return false
                                }
                                skippedBackchannels += 1
                                lookahead += 1
                            }
                            return false
                        }()

                        if overlapsLast || sandwichedBeforeResume {
                            turns[turns.count - 1].backchannels.append(seg)
                            continue
                        }
                    }
                }
            }

            if let last = turns.last, sameSpeaker(last.primarySegment, seg) {
                let gap = seg.startMS - last.endMS
                let lastText = last.segments.last?.displayText.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let endsTerminally = lastText.last.map { terminalPunctuation.contains($0) } ?? false
                let underSoftCap = (seg.endMS - last.startMS <= maxTurnDurationMS)
                    && (last.joinedDisplayText.count + seg.displayText.count <= maxTurnChars)
                if gap <= maxPauseMS && (underSoftCap || !endsTerminally || isIncompleteClauseEnding(lastText)) {
                    turns[turns.count - 1].segments.append(seg)
                    continue
                }
            }

            turns.append(TranscriptSpeakerTurn(segments: [seg], backchannels: []))
        }

        return turns
    }

    /// Coalesces consecutive live `CopilotTurn`s for smooth display in Stealth HUD, LiveDetailPane,
    /// and MenuBarPopover, keeping finalized text solid and appending any active draft inline via
    /// `draftTail`.
    public static func coalesceCopilotTurns(
        _ turns: [CopilotTurn],
        maxPauseMS: Int64 = 4_500,
        maxChars: Int = 200
    ) -> [CopilotTurn] {
        guard turns.count > 1 else { return turns }
        var out: [CopilotTurn] = []
        out.reserveCapacity(turns.count)

        func compatibleSpeaker(_ prev: CopilotTurn, _ next: CopilotTurn) -> Bool {
            guard prev.role == next.role else { return false }
            if prev.speakerName == next.speakerName { return true }
            if prev.speakerName == nil || next.speakerName == nil {
                return next.startMS - prev.endMS <= 3_000
            }
            return false
        }

        for index in turns.indices {
            let next = turns[index]

            // Skip breaking an ongoing live bubble across a brief intervening backchannel when
            // the primary speaker has already resumed right after it.
            if let last = out.last, !compatibleSpeaker(last, next),
               next.isFinal,
               isBackchannelText(next.text, durationMS: max(0, next.endMS - next.startMS)) {
                let lastText = (last.draftTail ?? last.text).trimmingCharacters(in: .whitespacesAndNewlines)
                let endedWithQuestion = (lastText.last == "？" || lastText.last == "?")
                if !endedWithQuestion,
                   index + 1 < turns.count,
                   compatibleSpeaker(last, turns[index + 1]),
                   turns[index + 1].startMS - last.endMS <= maxPauseMS {
                    continue
                }
            }

            if var prev = out.last, compatibleSpeaker(prev, next) {
                let gap = next.startMS - prev.endMS
                let currentLen = prev.text.count + (prev.draftTail?.count ?? 0)
                if gap <= maxPauseMS && (currentLen + next.text.count <= maxChars || !next.isFinal) {
                    prev.endMS = max(prev.endMS, next.endMS)
                    prev.speakerName = next.speakerName ?? prev.speakerName
                    prev.speakerOrigin = next.speakerOrigin ?? prev.speakerOrigin
                    prev.mentionsMe = prev.mentionsMe || next.mentionsMe
                    if let nextTrans = next.translatedText?.trimmingCharacters(in: .whitespacesAndNewlines), !nextTrans.isEmpty {
                        if let prevTrans = prev.translatedText?.trimmingCharacters(in: .whitespacesAndNewlines), !prevTrans.isEmpty {
                            prev.translatedText = joinParagraphSentences([prevTrans, nextTrans])
                        } else {
                            prev.translatedText = nextTrans
                        }
                    }

                    if !next.isFinal {
                        if !prev.isFinal {
                            prev.text = joinParagraphSentences([prev.text, next.text])
                        } else {
                            if let existingTail = prev.draftTail, !existingTail.isEmpty {
                                prev.draftTail = joinParagraphSentences([existingTail, next.text])
                            } else {
                                prev.draftTail = next.text
                            }
                        }
                    } else {
                        if !prev.isFinal {
                            prev.text = next.text
                            prev.isFinal = true
                            prev.draftTail = nil
                        } else {
                            prev.text = joinParagraphSentences([prev.text, next.text])
                            prev.draftTail = nil
                        }
                    }
                    out[out.count - 1] = prev
                    continue
                }
            }

            out.append(next)
        }
        return out
    }
}
