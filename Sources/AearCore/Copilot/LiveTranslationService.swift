import Foundation

public actor LiveTranslationService {
    private let transport: LLMStreamingTransport
    private var cache: [String: String] = [:]
    private var recency: [String] = []
    private var pending: [String: Task<String?, Never>] = [:]

    public init(streamingTransport: LLMStreamingTransport = URLSessionLLMStreamingTransport()) {
        transport = streamingTransport
    }

    public static func needsChineseTranslation(_ text: String) -> Bool {
        var han = 0, latin = 0, words = 0
        var inWord = false
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 65...90, 97...122:
                if !inWord { words += 1 }
                latin += 1
                inWord = true
            case 0x3400...0x9fff:
                han += 1
                inWord = false
            default:
                inWord = false
            }
        }
        if han == 0 { return latin >= 3 || (latin >= 2 && text.contains("?")) }
        return words >= 3 && latin >= 8 && latin >= han * 2
    }

    public func translateIfNeeded(
        _ text: String, glossary: [String] = [], recentContext: String? = nil,
        settings: LLMSettings, apiKey: String?, force: Bool = false,
        onPartial: (@Sendable (String) -> Void)? = nil
    ) async -> String? {
        let key = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !Task.isCancelled, !key.isEmpty, force || Self.needsChineseTranslation(key) else { return nil }
        if let value = cachedTranslation(for: key) {
            onPartial?(value)
            return value
        }
        if let existing = pending[key] {
            let result = await existing.value
            if let result, !Task.isCancelled { onPartial?(result) }
            return result
        }
        let task = Task<String?, Never> { [transport] in
            let result = try? await LLMClient.translateToChinese(
                englishText: key, glossary: glossary, recentContext: recentContext,
                settings: settings, apiKey: apiKey, streamingTransport: transport, onDelta: onPartial
            )
            guard !Task.isCancelled else { return nil }
            pending[key] = nil
            if let result {
                cache[key] = result
                recency.append(key)
                if recency.count > 256 { cache.removeValue(forKey: recency.removeFirst()) }
            }
            return result
        }
        pending[key] = task
        return await task.value
    }

    public func cachedTranslation(for text: String) -> String? {
        let key = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = cache[key] else { return nil }
        recency.removeAll { $0 == key }
        recency.append(key)
        return value
    }

    public func clearCache() {
        for task in pending.values { task.cancel() }
        pending.removeAll()
        cache.removeAll()
        recency.removeAll()
    }
}
