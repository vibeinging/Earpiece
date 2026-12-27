import Foundation

public typealias TokenizedQuery = FastSearchTokenizer.TokenizedQuery

public enum FastSearchTokenizer {
    public struct TokenizedQuery: Equatable, Sendable {
        public var terms: [String]
        public var exactSymbols: Set<String>
        public var bigrams: Set<String>
    }

    private static let stopWords: Set<String> = [
        "the", "an", "of", "and", "or", "to", "in", "on", "for", "at", "by", "with",
        "is", "are", "was", "were", "it", "this", "that", "we", "you", "can", "could",
        "would", "should", "do", "does", "what", "how", "why", "please", "about"
    ]
    private static let fillers = Set("的了呢吗啊嗯呃吧呀嘛哦是我你他她们这那就也都".unicodeScalars)
    private static let noise: Set<String> = ["什么", "怎么", "能否", "一下", "可以", "请问", "然后", "就是", "这个", "那个"]
    private static let noiseStarts = Set(noise.compactMap { $0.unicodeScalars.first })

    public static func tokenizeForIndex(_ text: String) -> (
        termFrequencies: [String: Int], exactSymbols: Set<String>, length: Int
    ) {
        var counts = [String: Int]()
        var symbols = Set<String>()
        var length = 0
        scan(text) { term, exact in
            counts[term, default: 0] += 1
            if exact { symbols.insert(term) }
            length += 1
        }
        return (counts, symbols, length)
    }

    public static func tokenizeQuery(_ query: String) -> TokenizedQuery {
        var result = TokenizedQuery(terms: [], exactSymbols: [], bigrams: [])
        var seen = Set<String>()
        scan(query) { term, exact in
            if exact { result.exactSymbols.insert(term) }
            if seen.insert(term).inserted {
                result.terms.append(term)
                if term.utf8.first ?? 0 >= 128 { result.bigrams.insert(term) }
            }
        }
        return result
    }

    private static func scan(_ text: String, emit: (String, Bool) -> Void) {
        var word = [UInt8]()
        func add(_ bytes: ArraySlice<UInt8>, exact: Bool) {
            guard let first = bytes.first,
                  bytes.count > 1 || (48...57).contains(first),
                  bytes.contains(where: { $0 != 95 }) else { return }
            let key = String(decoding: bytes, as: UTF8.self).lowercased()
            if !stopWords.contains(key) { emit(key, exact) }
        }
        func flush() {
            guard !word.isEmpty else { return }
            add(word[...], exact: true)
            var start = 0
            for i in word.indices {
                if word[i] == 95 {
                    add(word[start..<i], exact: false)
                    start = i + 1
                } else if i > start, (65...90).contains(word[i]),
                          !(65...90).contains(word[i - 1]) ||
                          (i + 1 < word.count && (97...122).contains(word[i + 1])) {
                    // Also split HTTPServer into HTTP and Server.
                    add(word[start..<i], exact: false)
                    start = i
                }
            }
            if start > 0 { add(word[start...], exact: false) }
            word.removeAll(keepingCapacity: true)
        }

        var previous: Unicode.Scalar?
        let scalars = text.unicodeScalars
        var cursor = scalars.startIndex
        while cursor < scalars.endIndex {
            let scalar = scalars[cursor]
            scalars.formIndex(after: &cursor)
            switch scalar.value {
            case 48...57, 65...90, 95, 97...122:
                previous = nil
                word.append(UInt8(scalar.value))
            case 0x4E00...0x9FFF:
                flush()
                if noiseStarts.contains(scalar), cursor < scalars.endIndex,
                   noise.contains(String(scalar) + String(scalars[cursor])) {
                    scalars.formIndex(after: &cursor)
                    previous = nil
                    continue
                }
                guard !fillers.contains(scalar) else { previous = nil; continue }
                if let last = previous {
                    emit(String(last) + String(scalar), false)
                }
                emit("u:" + String(scalar), false)
                previous = scalar
            default:
                flush()
                previous = nil
            }
        }
        flush()
    }

    static func bm25(frequency: Int, length: Int, average: Double, documents: Int, matches: Int) -> Double {
        let tf = Double(frequency)
        let idf = log(1 + (Double(documents - matches) + 0.5) / (Double(matches) + 0.5))
        return idf * tf * 2.5 / (tf + 1.5 * (0.25 + 0.75 * Double(length) / max(1, average)))
    }
}
