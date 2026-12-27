import AearCore
import CoreML
import FluidAudio
import Foundation

public actor SenseVoiceService {
    public static let shared = SenseVoiceService()

    public struct SegmentResult: Sendable, Equatable {
        public var text: String
        public var detectedLanguage: String?
        public var isNonSpeech: Bool

        public init(text: String, detectedLanguage: String? = nil, isNonSpeech: Bool = false) {
            self.text = text
            self.detectedLanguage = detectedLanguage
            self.isNonSpeech = isNonSpeech
        }
    }

    public static var preferredPrecision: SenseVoiceEncoderPrecision {
        #if arch(arm64)
        return .fp16
        #else
        return .fp32
        #endif
    }

    public static var modelDirectory: URL {
        let fm = FileManager.default
        let root = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? fm.temporaryDirectory
        return root.appendingPathComponent("FluidAudio/Models", isDirectory: true)
            .appendingPathComponent(Repo.senseVoiceSmall.folderName, isDirectory: true)
    }

    public static var modelIsDownloaded: Bool {
        SenseVoiceModels.modelsExist(at: modelDirectory, precision: preferredPrecision)
    }

    public static var modelDiskBytes: Int64 {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey]
        guard let files = FileManager.default.enumerator(at: modelDirectory, includingPropertiesForKeys: Array(keys))
        else { return 0 }
        var total: Int64 = 0
        for case let url as URL in files {
            if let info = try? url.resourceValues(forKeys: keys), info.isRegularFile == true {
                total += Int64(info.fileSize ?? 0)
            }
        }
        return total
    }

    private var manager: SenseVoiceManager?
    private var loading: Task<SenseVoiceManager, Error>?
    private var activeRequests = 0
    private var idleUnloadTask: Task<Void, Never>?
    /// Automatically unloads ~450 MB model weights from unified memory after 10 minutes of
    /// inactivity so 8 GB MacBook Airs stay light while sitting in standby.
    private static let idleUnloadSeconds: UInt64 = 600

    private func scheduleIdleUnload() {
        idleUnloadTask?.cancel()
        guard manager != nil else { return }
        idleUnloadTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.idleUnloadSeconds * 1_000_000_000)
            guard !Task.isCancelled else { return }
            await self?.unloadIfIdle()
        }
    }

    private func unloadIfIdle() {
        guard activeRequests == 0, loading == nil else { return }
        manager = nil
        idleUnloadTask = nil
    }

    public func prepare(progress: (@Sendable (Double) -> Void)? = nil) async throws {
        try Task.checkCancellation()
        if manager != nil { progress?(1); return }
        progress?(0)
        if let loading {
            _ = try await loading.value
        } else {
            let task = Task {
                let dir = Self.modelDirectory
                let precision = Self.preferredPrecision
                if !SenseVoiceModels.modelsExist(at: dir, precision: precision) {
                    var lastError: Error?
                    let retryDelaysNS: [UInt64] = [0, 1_200_000_000, 2_500_000_000]
                    for (attempt, delay) in retryDelaysNS.enumerated() {
                        try Task.checkCancellation()
                        if delay > 0 { try? await Task.sleep(nanoseconds: delay) }
                        do {
                            _ = try await SenseVoiceModels.download(precision: precision) { update in
                                progress?(min(0.95, max(0, update.fractionCompleted * 0.95)))
                            }
                            lastError = nil
                            break
                        } catch {
                            lastError = error
                            if attempt == retryDelaysNS.count - 1 { throw error }
                        }
                    }
                    if let lastError { throw lastError }
                }
                let models = try Self.loadOptimizedModels(from: dir, precision: precision)
                return SenseVoiceManager(models: models, language: 0, textNorm: 14)
            }
            loading = task
            defer { loading = nil }
            manager = try await task.value
        }
        try Task.checkCancellation()
        scheduleIdleUnload()
        progress?(1)
    }

    public func unloadAndDeleteModel() throws {
        guard loading == nil, activeRequests == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EBUSY),
                          userInfo: [NSLocalizedDescriptionKey: "SenseVoice 正在加载或转写，请稍后再删除。"])
        }
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        manager = nil
        if FileManager.default.fileExists(atPath: Self.modelDirectory.path) {
            try FileManager.default.removeItem(at: Self.modelDirectory)
        }
    }

    public func transcribeSamples(_ samples: [Float], corrector: GlossaryCorrector? = nil) async throws -> SegmentResult {
        try Task.checkCancellation()
        guard !samples.isEmpty else { return SegmentResult(text: "", isNonSpeech: true) }
        activeRequests += 1
        idleUnloadTask?.cancel()
        defer {
            activeRequests -= 1
            if activeRequests == 0 {
                scheduleIdleUnload()
            }
        }

        // Only explicit preparation may download. A broken local cache must allow Apple fallback.
        let recognizer: SenseVoiceManager
        if let manager {
            recognizer = manager
        } else if let loading {
            recognizer = try await loading.value
        } else {
            let models = try Self.loadOptimizedModels(from: Self.modelDirectory, precision: Self.preferredPrecision)
            recognizer = SenseVoiceManager(models: models, language: 0, textNorm: 14)
            manager = recognizer
        }

        var texts: [String] = []
        var language: String?
        var allNonSpeech = true
        for range in Self.splitLongSamples(samples) {
            try Task.checkCancellation()
            let audio = range == samples.indices ? samples : Array(samples[range])
            let result = try await recognizer.transcribeDetailed(audio: audio)
            try Task.checkCancellation()
            if Self.isNonSpeechHallucination(
                text: result.text, detectedLanguage: result.language,
                topEventTag: result.event?.tag, topEventProbability: result.event?.probability ?? 0
            ) {
                if language == nil { language = result.language }
                continue
            }
            if allNonSpeech || language == nil { language = result.language }
            allNonSpeech = false
            let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { texts.append(text) }
        }
        let text = texts.joined(separator: " ")
        return SegmentResult(text: corrector?.correct(text) ?? text, detectedLanguage: language, isNonSpeech: allNonSpeech)
    }

    /// Loads the CoreML SenseVoice models using `.cpuAndGPU` for the encoder so macOS 26
    /// avoids a ~125s ANE multi-bucket recompile on every process start (loads in ~4s and
    /// runs at >150x real-time on Metal GPU).
    private static func loadOptimizedModels(
        from directory: URL,
        precision: SenseVoiceEncoderPrecision
    ) throws -> SenseVoiceModels {
        let cpuConfig = MLModelConfiguration()
        cpuConfig.computeUnits = .cpuOnly

        let encoderConfig = MLModelConfiguration()
        #if arch(arm64)
        encoderConfig.computeUnits = .cpuAndGPU
        #else
        encoderConfig.computeUnits = .cpuOnly
        #endif

        let encoderBaseName: String
        switch precision {
        case .fp16: encoderBaseName = ModelNames.SenseVoice.encoder
        case .int8: encoderBaseName = ModelNames.SenseVoice.encoderInt8
        case .fp32: encoderBaseName = ModelNames.SenseVoice.encoderFp32
        }

        let preURL = directory.appendingPathComponent(ModelNames.SenseVoice.preprocessorFile)
        let encURL = directory.appendingPathComponent("\(encoderBaseName).mlmodelc")
        guard FileManager.default.fileExists(atPath: preURL.path),
              FileManager.default.fileExists(atPath: encURL.path) else {
            return try SenseVoiceModels.load(from: directory, precision: precision)
        }

        let preprocessor = try MLModel(contentsOf: preURL, configuration: cpuConfig)
        let encoder = try MLModel(contentsOf: encURL, configuration: encoderConfig)

        let vocabURL = directory.appendingPathComponent(ModelNames.SenseVoice.vocabularyFile)
        let vocabData = try Data(contentsOf: vocabURL)
        var vocabulary: [Int: String] = [:]
        if let arr = try? JSONSerialization.jsonObject(with: vocabData) as? [String] {
            for (i, tok) in arr.enumerated() { vocabulary[i] = tok }
        } else if let dict = try? JSONSerialization.jsonObject(with: vocabData) as? [String: String] {
            for (k, tok) in dict { if let i = Int(k) { vocabulary[i] = tok } }
        } else {
            return try SenseVoiceModels.load(from: directory, precision: precision)
        }
        return SenseVoiceModels(preprocessor: preprocessor, encoder: encoder, vocabulary: vocabulary)
    }

    public static func isNonSpeechHallucination(
        text: String, detectedLanguage: String?, topEventTag: String?, topEventProbability: Float
    ) -> Bool {
        if detectedLanguage == "nospeech" { return true }
        guard topEventProbability >= 0.72, let topEventTag,
              ["BGM", "Cough", "Sneeze", "Breath", "Applause", "Cry"].contains(topEventTag)
        else { return false }
        return text.lazy.filter { !$0.isPunctuation && !$0.isWhitespace }.prefix(4).count <= 3
    }

    /// Keep normal utterances intact. For long recordings search the last fifth of
    /// each window for the quietest 20 ms, preferring later cuts on ties.
    public static func splitLongSamples(
        _ samples: [Float], sampleRate: Int = 16_000, maxSeconds: Double = 25.0
    ) -> [Range<Int>] {
        guard !samples.isEmpty, sampleRate > 0, maxSeconds.isFinite, maxSeconds > 0 else { return [] }
        let limit = Double(sampleRate) * maxSeconds
        if limit >= Double(samples.count) || (maxSeconds == 25 && Double(samples.count) <= 28 * Double(sampleRate)) {
            return [samples.indices]
        }
        let size = max(1, Int(limit))
        let radius = min(size / 4, sampleRate / 100)
        var ranges: [Range<Int>] = []
        var start = 0
        while samples.count - start > size {
            let end = start + size
            var cut = end
            var minimum = Double.infinity
            if radius > 0 {
                for mid in stride(from: end - radius, through: end - size / 5, by: -radius) {
                    let energy = samples[(mid - radius)..<(mid + radius)].reduce(0.0) { $0 + Double($1) * Double($1) }
                    if energy < minimum {
                        minimum = energy
                        cut = mid
                    }
                }
            }
            ranges.append(start..<cut)
            start = cut
        }
        ranges.append(start..<samples.count)
        return ranges
    }
}
