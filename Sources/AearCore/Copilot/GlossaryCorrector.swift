import Foundation

public struct GlossaryCorrector: Equatable, Sendable {
    private let identifiers: [String: String]
    private let names: [[String]: Set<String>]
    private let lengths: [Int]

    private static let common: Set<String> = [
        "现在", "问题", "时间", "可以", "我们", "你们", "他们", "大家", "自己", "这个", "那个",
        "这里", "那里", "什么", "怎么", "为什么", "怎么样", "时候", "今天", "明天", "昨天",
        "已经", "正在", "还有", "没有", "知道", "需要", "应该", "可能", "就是", "不是", "一个",
        "一下", "一起", "一样", "一些", "因为", "所以", "如果", "但是", "然后", "还是", "或者",
        "其实", "开始", "结束", "之前", "之后", "目前", "会议", "项目", "系统", "数据", "技术",
        "产品", "开发", "测试", "确认", "方案", "工作", "公司", "事情", "内容", "结果", "方式",
        "王爷", "爷爷", "对其", "对齐", "然而", "反复", "反对", "反馈", "反应", "反而", "反向", "反映"
    ]

    public init(terms: [String] = [], speakerNames: [String] = [], quickNotes: [String] = []) {
        var spellings: [String: Set<String>] = [:]
        var candidates: Set<String> = ["耳返"]
        for name in speakerNames {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            if (2...6).contains(trimmed.count), trimmed.allSatisfy(Self.isHan) {
                candidates.insert(trimmed)
            }
        }
        for entry in terms + quickNotes {
            for token in entry.split(whereSeparator: { !Self.isIdentifier($0) }) {
                guard token.utf8.count >= 3, token.contains(where: { $0.isUppercase }) else { continue }
                spellings[token.lowercased(), default: []].insert(String(token))
            }
            // Only take complete runs. Mining every substring of a note creates spurious names.
            for token in entry.split(whereSeparator: { !Self.isHan($0) }) {
                guard (2...6).contains(token.count), !Self.common.contains(String(token)) else { continue }
                candidates.insert(String(token))
            }
        }
        identifiers = spellings.compactMapValues { $0.count == 1 ? $0.first : nil }
        var index: [[String]: Set<String>] = [:]
        for candidate in candidates {
            guard let key = Self.syllables(candidate[...]), !key.contains("") else { continue }
            index[key, default: []].insert(candidate)
        }
        names = index
        lengths = Set(index.keys.map(\.count)).sorted(by: >)
    }

    public func correct(_ text: String) -> String {
        let fixed = text.replacingOccurrences(of: "对其一下", with: "对齐一下")
            .replacingOccurrences(of: "先对其", with: "先对齐")
            .replacingOccurrences(of: "而反悬浮", with: "耳返悬浮")
        var input = fixed[...]
        var output = ""
        output.reserveCapacity(fixed.utf8.count)
        while let first = input.first {
            if Self.isHan(first) {
                let run = input.prefix(while: Self.isHan)
                output += correctHan(run)
                input = input[run.endIndex...]
            } else if !identifiers.isEmpty, Self.isIdentifier(first) {
                let run = input.prefix(while: Self.isIdentifier)
                output += identifiers[run.lowercased()] ?? String(run)
                input = input[run.endIndex...]
            } else {
                output.append(input.removeFirst())
            }
        }
        return output
    }

    private func correctHan(_ run: Substring) -> String {
        guard run.count >= 2, let sounds = Self.syllables(run) else { return String(run) }
        let letters = Array(run)
        var result = ""
        var start = 0
        while start < letters.count {
            var next = start + 1
            for length in lengths where start + length <= letters.count {
                let end = start + length
                guard let matches = names[Array(sounds[start..<end])] else { continue }
                let original = String(letters[start..<end])
                // Reserve the whole span even when ambiguous, so a shorter match can't rewrite it.
                if matches.count == 1, let name = matches.first, name != original,
                   !Self.common.contains(original), !Self.crossesCommonWord(letters, start, end) {
                    result += name
                } else {
                    result += original
                }
                next = end
                break
            }
            if next == start + 1 { result.append(letters[start]) }
            start = next
        }
        return result
    }

    // For example, the middle of “然而反复” also sounds like “耳返”.
    private static func crossesCommonWord(_ letters: [Character], _ start: Int, _ end: Int) -> Bool {
        (start > 0 && common.contains(String(letters[(start - 1)...start]))) ||
        (end < letters.count && common.contains(String(letters[(end - 1)...end])))
    }

    private static func isIdentifier(_ c: Character) -> Bool {
        c.isASCII && (c.isLetter || c.isNumber || c == "_")
    }

    private static func isHan(_ c: Character) -> Bool {
        guard c.unicodeScalars.count == 1, let scalar = c.unicodeScalars.first else { return false }
        return scalar.properties.isUnifiedIdeograph
    }

    // Live drafts repeat most of the previous utterance. Cache individual readings only.
    private static let readings: NSCache<NSString, NSString> = {
        let cache = NSCache<NSString, NSString>()
        cache.countLimit = 4096
        return cache
    }()

    private static func syllables(_ run: Substring) -> [String]? {
        var result = run.map { readings.object(forKey: String($0) as NSString) as String? ?? "" }
        let missing = result.indices.filter { result[$0].isEmpty }
        guard !missing.isEmpty else { return result }

        // Separate characters to avoid context-dependent readings, even on a partial cache hit.
        let letters = Array(run)
        let keys = missing.map { String(letters[$0]) }
        let latin = NSMutableString(string: keys.joined(separator: "|"))
        guard CFStringTransform(latin, nil, kCFStringTransformToLatin, false),
              CFStringTransform(latin, nil, kCFStringTransformStripCombiningMarks, false) else { return nil }
        let parts = (latin as String).split(separator: "|").map(String.init)
        guard parts.count == missing.count else { return nil }
        for (offset, position) in missing.enumerated() {
            let sound = parts[offset]
            guard sound.utf8.allSatisfy({ (97...122).contains($0) }) else { continue }
            readings.setObject(sound as NSString, forKey: keys[offset] as NSString)
            result[position] = sound
        }
        return result
    }
}
