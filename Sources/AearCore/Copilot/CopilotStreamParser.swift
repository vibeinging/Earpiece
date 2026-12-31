import Foundation

public struct CopilotStreamParser: Sendable {
    private enum Field: String, CaseIterable, Sendable {
        case focus = "[FOCUS]"
        case subtext = "[SUBTEXT]"
        case evidence = "[EVIDENCE]"
        case replyA = "[REPLY_A]"
        case replyB = "[REPLY_B]"
        case cue = "[CUE]"
    }

    private var field: Field?
    private var pending = ""
    private var body = ""
    private var thinkPending = ""
    private var insideThink = false
    private var snapshot = CopilotInsightSnapshot()
    private var card: CopilotEvidenceCard
    private var replies: [Field: CopilotReplyOption] = [:]

    public init(baseEvidenceQuery: String = "", baseCitations: [String] = []) {
        card = CopilotEvidenceCard(query: baseEvidenceQuery, conclusion: "", citations: baseCitations)
    }

    public mutating func ingest(_ delta: String) -> CopilotInsightSnapshot {
        snapshot.isStreaming = true
        snapshot.lastUpdatedMS = DayTime.nowMS()
        let filtered = stripThinkDelta(delta)
        for character in filtered {
            if character == "[" {
                body += pending
                pending = "["
            } else if pending.isEmpty {
                body.append(character)
            } else {
                pending.append(character)
                if let next = Field(rawValue: pending) {
                    updateField()
                    field = next
                    body = ""
                    pending = ""
                } else if !Field.allCases.contains(where: { $0.rawValue.hasPrefix(pending) }) {
                    body += pending
                    pending = ""
                }
            }
        }
        updateField()
        return snapshot
    }

    public mutating func finish(triggerReason: String = "") -> CopilotInsightSnapshot {
        snapshot.lastUpdatedMS = DayTime.nowMS()
        snapshot.isStreaming = false
        snapshot.lastTriggerReason = triggerReason
        if !insideThink, !thinkPending.isEmpty {
            body += thinkPending
        }
        thinkPending = ""
        insideThink = false
        body += pending
        pending = ""
        updateField()
        if field == nil { snapshot.focus = body.trimmingCharacters(in: .whitespacesAndNewlines) }
        return snapshot
    }

    private mutating func stripThinkDelta(_ delta: String) -> String {
        let openTag = "<think>"
        let closeTag = "</think>"
        var out = ""
        for ch in delta {
            if insideThink {
                if ch == "<" {
                    thinkPending = "<"
                } else if !thinkPending.isEmpty {
                    thinkPending.append(ch)
                    if thinkPending == closeTag {
                        insideThink = false
                        thinkPending = ""
                    } else if !closeTag.hasPrefix(thinkPending) {
                        thinkPending = ""
                    }
                }
            } else {
                if ch == "<" {
                    out += thinkPending
                    thinkPending = "<"
                } else if thinkPending.isEmpty {
                    out.append(ch)
                } else {
                    thinkPending.append(ch)
                    if thinkPending == openTag {
                        insideThink = true
                        thinkPending = ""
                    } else if !openTag.hasPrefix(thinkPending) {
                        out += thinkPending
                        thinkPending = ""
                    }
                }
            }
        }
        return out
    }

    private mutating func updateField() {
        guard let field else { return }
        let value = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        switch field {
        case .focus: snapshot.focus = value
        case .subtext: snapshot.subtext = value
        case .cue: snapshot.interjectionCue = value
        case .evidence:
            card.updatedMS = snapshot.lastUpdatedMS
            card.conclusion = value
            card.isFactMismatchWarning = value.unicodeScalars.contains("⚠") || value.contains("事实出入")
            snapshot.evidence = card
        case .replyA, .replyB:
            let bilingual = value.components(separatedBy: "||")
            var primary = bilingual[0]
            var stance = field == .replyA ? "A" : "B"
            if let bar = primary.firstIndex(of: "|") {
                stance = primary[..<bar].trimmingCharacters(in: .whitespacesAndNewlines)
                primary = String(primary[primary.index(after: bar)...])
            }
            primary = primary.trimmingCharacters(in: .whitespacesAndNewlines)
            let hint = bilingual.dropFirst().joined(separator: "||").trimmingCharacters(in: .whitespacesAndNewlines)
            replies[field] = primary.isEmpty ? nil : CopilotReplyOption(
                stance: stance, primaryText: primary, chineseHint: hint.isEmpty ? nil : hint
            )
            snapshot.replies = [replies[.replyA], replies[.replyB]].compactMap { $0 }
        }
    }
}
