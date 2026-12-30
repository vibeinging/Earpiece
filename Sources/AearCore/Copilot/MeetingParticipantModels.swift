import Foundation

public enum LiveParticipantSource: String, Codable, Equatable, Sendable {
    case calendar
    case window
    case voiceprint
}

public struct MeetingParticipantSnapshot: Equatable, Sendable {
    public var meetingTitle: String?
    public var appDisplayName: String?
    public var activeSpeakerName: String?
    public var activeSpeakerUpdatedMS: Int64?
    public var participants: [String]
    public var accessibilityAuthorized: Bool

    public init(
        meetingTitle: String? = nil,
        appDisplayName: String? = nil,
        activeSpeakerName: String? = nil,
        activeSpeakerUpdatedMS: Int64? = nil,
        participants: [String] = [],
        accessibilityAuthorized: Bool = false
    ) {
        self.meetingTitle = meetingTitle
        self.appDisplayName = appDisplayName
        self.activeSpeakerName = activeSpeakerName
        self.activeSpeakerUpdatedMS = activeSpeakerUpdatedMS
        self.participants = participants
        self.accessibilityAuthorized = accessibilityAuthorized
    }
}

public enum MeetingAXTextParser {
    public struct ParsedWindowInfo: Equatable, Sendable {
        public var meetingTitle: String?
        public var activeSpeaker: String?
        public var participants: [String]

        public init(meetingTitle: String? = nil, activeSpeaker: String? = nil, participants: [String] = []) {
            self.meetingTitle = meetingTitle
            self.activeSpeaker = activeSpeaker
            self.participants = participants
        }
    }

    private static let ignored: Set<String> = [
        "静音", "取消静音", "解除静音", "开启视频", "关闭视频", "共享屏幕", "停止共享", "参会者", "参会人",
        "成员", "聊天", "录制", "正在录制", "举手", "更多", "离开", "离开会议", "结束", "结束会议",
        "设置", "最小化", "最大化", "关闭", "全屏", "语音通话", "视频通话", "通话中", "腾讯会议",
        "飞书", "飞书会议", "钉钉", "微信", "企业微信", "我", "本人", "主持人", "正在讲话", "正在发言",
        "当前发言", "主讲人", "发言人", "麦克风", "摄像头", "邀请", "管理成员", "共享", "字幕",
        "zoom", "zoom meeting", "zoom workplace", "teams", "microsoft teams", "google chrome",
        "facetime", "qq", "wechat", "mute", "unmute", "start video", "stop video", "share screen",
        "participants", "attendees", "chat", "record", "recording", "leave", "end", "settings", "more", "reaction",
        "reactions", "security", "notes", "apps", "whiteboards", "ai companion", "host", "you", "me",
        "talking", "speaking", "active speaker", "raise hand", "stop sharing", "leave meeting", "muted"
    ]

    private static let speakerPrefix = #"(?:正在讲话|正在发言|当前发言|主讲人|发言人|talking|speaking|active\s+speaker)"#
    private static let standalonePrefix = try! NSRegularExpression(
        pattern: #"^\#(speakerPrefix)\s*[:：]?$"#, options: .caseInsensitive
    )
    private static let speaker = try! NSRegularExpression(
        pattern: #"^(?:\#(speakerPrefix)\s*[:：]\s*(.*)|(.+?)\s*(?:正在讲话|正在发言|\s+is\s+(?:talking|speaking)))$"#,
        options: .caseInsensitive
    )
    private static let roster = try! NSRegularExpression(
        pattern: #"^(?:参会[人者]|成员|participants|attendees)\s*[:：]\s*(.*)$"#,
        options: .caseInsensitive
    )
    private static let status = try! NSRegularExpression(pattern: #"[\(（\[【]([^\)）\]】]*)[\)）\]】]$"#)
    private static let selfMarker = try! NSRegularExpression(pattern: #"我|\b(?:me|you)\b"#, options: .caseInsensitive)
    private static let callSuffix = try! NSRegularExpression(
        pattern: #"\s*(?:[-·–—|]\s*)?(?:企业微信|微信|FaceTime|QQ|语音通话|视频通话|通话中)$"#,
        options: .caseInsensitive
    )
    private static let han = try! NSRegularExpression(pattern: #"\p{Han}"#)
    private static let namePattern = try! NSRegularExpression(pattern: #"^[\p{L}\p{M}\p{N} .·'’_-]+$"#)

    private static func match(_ regex: NSRegularExpression, in text: String) -> NSTextCheckingResult? {
        regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))
    }

    private static func cleanName(_ raw: String, excluding excluded: Set<String>) -> String? {
        guard raw.rangeOfCharacter(from: CharacterSet(charactersIn: "@/\\")) == nil else { return nil }
        var name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while let suffix = match(status, in: name), let label = Range(suffix.range(at: 1), in: name),
              let range = Range(suffix.range, in: name) {
            guard match(selfMarker, in: String(name[label])) == nil else { return nil }
            name = name[..<range.lowerBound].trimmingCharacters(in: .whitespaces)
        }
        let words = name.split(whereSeparator: \.isWhitespace)
        name = words.joined(separator: " ")
        guard (2...32).contains(name.count), name.contains(where: \.isLetter),
              match(namePattern, in: name) != nil,
              match(han, in: name) != nil ? name.count <= 12 : words.count <= 4,
              !excluded.contains(name.lowercased()) else { return nil }
        return name
    }

    public static func parse(
        appName: String?,
        isOneOnOneCallApp: Bool,
        windowTitles: [String],
        axTexts: [String],
        excludedSelfNames: Set<String> = []
    ) -> ParsedWindowInfo {
        func lines(_ values: [String]) -> [String] {
            values.flatMap { $0.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) }
                .map { $0.trimmingCharacters(in: .whitespaces) }
        }
        let titles = lines(windowTitles).filter { !$0.isEmpty }
        let app = appName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        var excluded = ignored.union(excludedSelfNames.map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        })
        excluded.insert(app)
        var result = ParsedWindowInfo()
        var seen = Set<String>()
        func add(_ name: String) {
            if seen.insert(name.lowercased()).inserted { result.participants.append(name) }
        }
        func addList(_ list: Substring) {
            for raw in list.split(whereSeparator: { ",，、;；".contains($0) }) {
                guard let name = cleanName(String(raw), excluding: excluded) else { continue }
                add(name)
            }
        }

        // Explicit speaker labels outrank call titles and ordinary roster entries.
        func collectSpeakers(from lines: [String], allowSplit: Bool) -> [String] {
            var remaining: [String] = []
            var expectsName = false
            for line in lines {
                let followsPrefix = expectsName
                expectsName = allowSplit && match(standalonePrefix, in: line) != nil
                if expectsName { continue }
                // A new label has its own meaning, even immediately after an empty prefix.
                if let hit = match(speaker, in: line) {
                    let group = hit.range(at: 1).location == NSNotFound ? 2 : 1
                    if let range = Range(hit.range(at: group), in: line) { addList(line[range]) }
                } else if followsPrefix, match(roster, in: line) == nil {
                    addList(line[...])
                } else {
                    remaining.append(line)
                }
            }
            return remaining
        }
        let otherTexts = collectSpeakers(from: lines(axTexts), allowSplit: true)
        let otherTitles = collectSpeakers(from: titles, allowSplit: false)
        // Only distinct explicit speakers have been collected so far. Never pick one from a mix.
        if result.participants.count == 1 { result.activeSpeaker = result.participants.first }
        if isOneOnOneCallApp {
            for var title in otherTitles {
                while let suffix = match(callSuffix, in: title), let range = Range(suffix.range, in: title) {
                    title.removeSubrange(range)
                }
                guard let name = cleanName(title, excluding: excluded) else { continue }
                add(name)
            }
            if result.activeSpeaker == nil, result.participants.count == 1 {
                result.activeSpeaker = result.participants.first
            }
        } else {
            result.meetingTitle = otherTitles.first {
                !ignored.contains($0.lowercased()) && $0.lowercased() != app && match(roster, in: $0) == nil
            }
            if let title = result.meetingTitle { excluded.insert(title.lowercased()) }
        }
        // Unlabeled AX text can be chat content even when it looks like a name.
        for line in otherTexts + otherTitles {
            if let hit = match(roster, in: line), let range = Range(hit.range(at: 1), in: line) {
                addList(line[range])
            }
        }
        return result
    }
}

public enum SelfMentionDetector {
    private static let generic: Set<String> = ["我", "本人", "自己", "me", "i", "self"]
    private static let ignoredSystemNames: Set<String> = [
        "mac", "macbook", "imac", "admin", "administrator", "user", "guest", "root", "apple", "owner", "default",
    ]

    public static func systemDefaultAliases() -> [String] {
        #if os(macOS)
        var candidates: [String] = []
        let full = NSFullUserName().trimmingCharacters(in: .whitespacesAndNewlines)
        let short = NSUserName().trimmingCharacters(in: .whitespacesAndNewlines)
        if !full.isEmpty { candidates.append(full) }
        if !short.isEmpty { candidates.append(short) }
        var seen = generic.union(ignoredSystemNames)
        return candidates.compactMap { raw in
            let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard (2...32).contains(cleaned.count), seen.insert(cleaned.lowercased()).inserted else { return nil }
            return cleaned
        }
        #else
        return []
        #endif
    }

    public static func parseAliases(_ raw: String, fallbackSelfSpeakerName: String? = nil) -> [String] {
        var values = raw.components(separatedBy: CharacterSet(charactersIn: ",、，;；\n\r"))
        if let fallbackSelfSpeakerName { values.append(fallbackSelfSpeakerName) }
        var seen = generic
        return values.compactMap {
            let alias = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            guard alias.count >= 2, seen.insert(alias.lowercased()).inserted else { return nil }
            return alias
        }
    }

    /// Parses explicit aliases and falls back to the macOS account display name when the user left aliases blank.
    public static func effectiveAliases(
        _ raw: String,
        fallbackSelfSpeakerName: String? = nil,
        systemFallbacks: [String]? = nil
    ) -> [String] {
        var result = parseAliases(raw, fallbackSelfSpeakerName: fallbackSelfSpeakerName)
        if raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            var seen = Set(result.map { $0.lowercased() }).union(generic)
            for name in (systemFallbacks ?? systemDefaultAliases()) {
                let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed.count >= 2, seen.insert(trimmed.lowercased()).inserted else { continue }
                result.append(trimmed)
            }
        }
        return result
    }

    public static func mentionsSelf(in text: String, aliases: [String]) -> String? {
        for alias in aliases.sorted(by: { $0.count > $1.count }) {
            guard alias.count >= 2, !generic.contains(alias.lowercased()) else { continue }
            if alias.utf8.allSatisfy({ $0 < 128 }) {
                let literal = NSRegularExpression.escapedPattern(for: alias)
                let pattern = "(?<![A-Za-z0-9])\(literal)(?![A-Za-z0-9])"
                if text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil { return alias }
            } else if text.contains(alias) {
                return alias
            }
        }
        return nil
    }
}
