import Foundation

/// Built-in OpenAI-compatible model provider presets for Mac A-ear.
public enum LLMPreset: String, Codable, Equatable, Sendable, CaseIterable {
    case deepseek
    case qwen
    case doubao
    case openai
    case ollama
    case custom

    public var label: String {
        switch self {
        case .deepseek: return "DeepSeek"
        case .qwen: return "通义千问 (DashScope)"
        case .doubao: return "火山豆包 (Ark)"
        case .openai: return "OpenAI"
        case .ollama: return "本机 Ollama（纯离线）"
        case .custom: return "自定义 OpenAI 兼容"
        }
    }

    public var defaultBaseURL: String {
        switch self {
        case .deepseek: return "https://api.deepseek.com/v1"
        case .qwen: return "https://dashscope.aliyuncs.com/compatible-mode/v1"
        case .doubao: return "https://ark.cn-beijing.volces.com/api/v3"
        case .openai: return "https://api.openai.com/v1"
        case .ollama: return "http://127.0.0.1:11434/v1"
        case .custom: return "https://api.openai.com/v1"
        }
    }

    public var defaultModel: String {
        switch self {
        case .deepseek: return "deepseek-chat"
        case .qwen: return "qwen-plus"
        case .doubao: return "doubao-1-5-pro-32k-250115"
        case .openai: return "gpt-4o-mini"
        case .ollama: return "qwen2.5:7b"
        case .custom: return "gpt-4o-mini"
        }
    }

    /// Low-latency non-thinking model recommended for live meeting teleprompter and translation.
    public var defaultFastCopilotModel: String {
        switch self {
        case .deepseek: return "deepseek-chat"
        case .qwen: return "qwen-turbo"
        case .doubao: return "doubao-1-5-lite-32k-250115"
        case .openai: return "gpt-4o-mini"
        case .ollama: return ""
        case .custom: return ""
        }
    }

    public var requiresAPIKey: Bool {
        self != .ollama
    }
}

/// Configuration for the optional built-in LLM used for overlap fusion, ASR polishing,
/// and in-app conversation summaries. API keys are stored separately in the OS Keychain.
public struct LLMSettings: Equatable, Sendable {
    public var enabled: Bool = false
    public var preset: LLMPreset = .deepseek
    public var baseURL: String = LLMPreset.deepseek.defaultBaseURL
    public var model: String = LLMPreset.deepseek.defaultModel
    public var copilotModel: String = ""
    public var effectiveCopilotModel: String {
        let fast = copilotModel.trimmingCharacters(in: .whitespacesAndNewlines)
        return fast.isEmpty ? model.trimmingCharacters(in: .whitespacesAndNewlines) : fast
    }

    /// Detects reasoning/thinking models whose long chain-of-thought stalls live 1-second teleprompter UX.
    public static func isLikelySlowReasoningModel(_ modelName: String) -> Bool {
        let lower = modelName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return false }
        let markers = ["reasoner", "-r1", "/r1", "qwq", "thinking", "deep-research"]
        if markers.contains(where: { lower.contains($0) }) { return true }
        return lower == "o1" || lower.hasPrefix("o1-") || lower == "o3" || lower.hasPrefix("o3-")
    }

    public var autoOptimizeOverlaps: Bool = true
    public var autoSummarizeConversations: Bool = true

    public var temperatureOverride: Double?
    public var maxTokensOverride: Int?
    public var summaryMaxTokensOverride: Int?
    public var lightMaxTokensOverride: Int?
    public var extraBodyJSON: String
    public var extraHeadersJSON: String

    public init(
        enabled: Bool = false,
        preset: LLMPreset = .deepseek,
        baseURL: String? = nil,
        model: String? = nil,
        autoOptimizeOverlaps: Bool = true,
        autoSummarizeConversations: Bool = true,
        copilotModel: String = "",
        temperatureOverride: Double? = nil,
        maxTokensOverride: Int? = nil,
        summaryMaxTokensOverride: Int? = nil,
        lightMaxTokensOverride: Int? = nil,
        extraBodyJSON: String = "",
        extraHeadersJSON: String = ""
    ) {
        self.enabled = enabled
        self.preset = preset
        self.baseURL = baseURL ?? preset.defaultBaseURL
        self.model = model ?? preset.defaultModel
        self.copilotModel = copilotModel
        self.autoOptimizeOverlaps = autoOptimizeOverlaps
        self.autoSummarizeConversations = autoSummarizeConversations
        self.temperatureOverride = temperatureOverride
        self.maxTokensOverride = maxTokensOverride
        self.summaryMaxTokensOverride = summaryMaxTokensOverride
        self.lightMaxTokensOverride = lightMaxTokensOverride
        self.extraBodyJSON = extraBodyJSON
        self.extraHeadersJSON = extraHeadersJSON
    }

    public func effectiveTemperature(_ fallback: Double) -> Double {
        temperatureOverride ?? fallback
    }

    public func effectiveMaxTokens(_ fallback: Int) -> Int {
        guard let value = maxTokensOverride, value > 0 else { return fallback }
        return value
    }

    func summaryMaxTokens(_ fallback: Int) -> Int {
        summaryMaxTokensOverride ?? effectiveMaxTokens(fallback)
    }

    func lightMaxTokens(_ fallback: Int) -> Int {
        lightMaxTokensOverride ?? effectiveMaxTokens(fallback)
    }

    public func validateRequestOverrides() throws {
        if let temperatureOverride,
           !temperatureOverride.isFinite || temperatureOverride < 0 || temperatureOverride > 2 {
            throw LLMError.invalidConfig("温度覆盖值需在 0 到 2 之间")
        }
        if let maxTokensOverride, maxTokensOverride <= 0 {
            throw LLMError.invalidConfig("Max Tokens 覆盖值需为正整数")
        }
        if let summaryMaxTokensOverride, summaryMaxTokensOverride <= 0 {
            throw LLMError.invalidConfig("纪要与纠错的 Max Tokens 需为正整数")
        }
        if let lightMaxTokensOverride, lightMaxTokensOverride <= 0 {
            throw LLMError.invalidConfig("副驾与轻任务的 Max Tokens 需为正整数")
        }
        _ = try extraBodyObject()
        _ = try extraHeadersObject()
    }

    public var requestOverridesError: String? {
        do {
            try validateRequestOverrides()
            return nil
        } catch let error as LLMError {
            return error.errorDescription
        } catch {
            return String(describing: error)
        }
    }

    public func extraBodyObject() throws -> [String: JSONValue] {
        try Self.decodeExtraJSONObject(extraBodyJSON, label: "额外请求体")
    }

    public func extraHeadersObject() throws -> [String: String] {
        let object = try Self.decodeExtraJSONObject(extraHeadersJSON, label: "额外请求头")
        var headers: [String: String] = [:]
        for (key, value) in object {
            guard !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  case .string(let str) = value else {
                throw LLMError.invalidConfig("额外请求头的键必须非空且值必须是字符串")
            }
            headers[key] = str
        }
        return headers
    }

    private static func decodeExtraJSONObject(_ raw: String, label: String) throws -> [String: JSONValue] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return [:] }
        guard let object = JSONValue.decodeObject(from: trimmed) else {
            throw LLMError.invalidConfig("\(label)必须是合法的 JSON 对象")
        }
        return object
    }

    /// True when this configuration points at a local OpenAI-compatible proxy (e.g. Ollama, LM Studio, local gateway).
    public var isLocalEndpoint: Bool {
        guard let host = URL(string: baseURL.trimmingCharacters(in: .whitespacesAndNewlines))?.host?.lowercased() else {
            return false
        }
        return host == "127.0.0.1" || host == "localhost" || host == "::1"
    }

    public var requiresAPIKey: Bool {
        preset.requiresAPIKey && !isLocalEndpoint
    }

    public func isReady(apiKey: String?) -> Bool {
        guard enabled else { return false }
        let trimmedURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty, !trimmedModel.isEmpty else { return false }
        if requiresAPIKey {
            let trimmedKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return !trimmedKey.isEmpty
        }
        return true
    }

    public mutating func applyPreset(_ newPreset: LLMPreset) {
        preset = newPreset
        baseURL = newPreset.defaultBaseURL
        model = newPreset.defaultModel
        copilotModel = ""
    }
}

extension LLMSettings: Codable {
    private enum CodingKeys: String, CodingKey {
        case enabled, preset, baseURL, model, copilotModel, autoOptimizeOverlaps, autoSummarizeConversations
        case temperatureOverride, maxTokensOverride, summaryMaxTokensOverride, lightMaxTokensOverride
        case extraBodyJSON, extraHeadersJSON
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let decodedPreset = (try? values.decode(LLMPreset.self, forKey: .preset)) ?? .deepseek
        enabled = (try? values.decode(Bool.self, forKey: .enabled)) ?? false
        preset = decodedPreset
        baseURL = (try? values.decode(String.self, forKey: .baseURL)) ?? decodedPreset.defaultBaseURL
        model = (try? values.decode(String.self, forKey: .model)) ?? decodedPreset.defaultModel
        copilotModel = (try? values.decode(String.self, forKey: .copilotModel)) ?? ""
        autoOptimizeOverlaps = (try? values.decode(Bool.self, forKey: .autoOptimizeOverlaps)) ?? true
        autoSummarizeConversations = (try? values.decode(Bool.self, forKey: .autoSummarizeConversations)) ?? true
        temperatureOverride = try? values.decode(Double.self, forKey: .temperatureOverride)
        maxTokensOverride = try? values.decode(Int.self, forKey: .maxTokensOverride)
        summaryMaxTokensOverride = try? values.decode(Int.self, forKey: .summaryMaxTokensOverride)
        lightMaxTokensOverride = try? values.decode(Int.self, forKey: .lightMaxTokensOverride)
        extraBodyJSON = (try? values.decode(String.self, forKey: .extraBodyJSON)) ?? ""
        extraHeadersJSON = (try? values.decode(String.self, forKey: .extraHeadersJSON)) ?? ""
    }
}
