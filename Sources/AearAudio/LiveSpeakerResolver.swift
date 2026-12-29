import AearCore
import Foundation

public struct LiveSpeakerResolution: Equatable, Sendable {
    public var name: String
    public var origin: LiveParticipantSource
    public var score: Double?
    public var newlyEnrolledSpeaker: Bool
}

public actor LiveSpeakerResolver {
    public typealias EmbeddingExtractor = @Sendable ([Float]) async throws -> (vector: [Float], speechMS: Int64)?

    private struct Library {
        let speakersByID: [String: SpeakerRecord]
        let positiveVectorsBySpeakerID: [String: [[Float]]]
        let matcher: SpeakerMatcher
    }

    private let store: Store
    private let voiceprintService: VoiceprintService
    private let extractor: EmbeddingExtractor?
    private var settings: SpeakerMatcher.Settings
    private var cache: Library?
    private var history: [(timeMS: Int64, name: String?)] = []
    private var session = UUID()

    public init(
        store: Store,
        voiceprintService: VoiceprintService = VoiceprintService(),
        matcherSettings: SpeakerMatcher.Settings = .standard,
        extractor: EmbeddingExtractor? = nil
    ) {
        self.store = store
        self.voiceprintService = voiceprintService
        self.settings = matcherSettings
        self.extractor = extractor
    }

    public func updateSettings(_ settings: SpeakerMatcher.Settings) {
        guard settings != self.settings else { return }
        self.settings = settings
        invalidateCache()
    }

    public func invalidateCache() {
        cache = nil
    }

    public func recordWindowActiveSpeaker(_ name: String?, atMS: Int64 = DayTime.nowMS()) {
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let index = history.lastIndex { $0.timeMS <= atMS }.map { $0 + 1 } ?? 0
        history.insert((atMS, trimmed == "" ? nil : trimmed), at: index)
        let cutoff = (history.last?.timeMS ?? atMS) - 60_000
        history.removeAll { $0.timeMS < cutoff }
    }

    public func clearWindowHistory() {
        history.removeAll()
        session = UUID()
    }

    private func windowName(startMS: Int64, endMS: Int64) -> String? {
        var candidate: String?
        for observation in history where observation.timeMS >= startMS - 400 && observation.timeMS <= endMS + 400 {
            guard let name = observation.name else { continue }
            if let candidate, candidate.caseInsensitiveCompare(name) != .orderedSame { return nil }
            candidate = name
        }
        if let candidate { return candidate }

        // A nil observation explicitly ends the previous speaker's turn.
        let recent = history.filter { $0.timeMS >= startMS - 2_500 && $0.timeMS <= startMS }
        guard let latest = recent.last?.name,
              recent.compactMap(\.name).allSatisfy({ $0.caseInsensitiveCompare(latest) == .orderedSame })
        else { return nil }
        return latest
    }

    private func library() throws -> Library {
        if let cache { return cache }
        let peers = try store.speakers().filter { !$0.isSelf }
        let byID = Dictionary(uniqueKeysWithValues: peers.map { ($0.id, $0) })
        let samples = try store.speakerSamples().filter { byID[$0.speakerID] != nil }
        var positives: [String: [[Float]]] = [:]
        for sample in samples where !sample.negative {
            positives[sample.speakerID, default: []].append(sample.vector)
        }
        let library = Library(speakersByID: byID, positiveVectorsBySpeakerID: positives,
                              matcher: SpeakerMatcher(samples: samples, settings: settings))
        cache = library
        return library
    }

    private func match(_ vector: [Float], in library: Library, participants: [String]) -> LiveSpeakerResolution? {
        let scores = library.matcher.scores(for: vector)
        guard let best = scores.first, let speaker = library.speakersByID[best.speakerID] else { return nil }
        let margin = best.score - (scores.dropFirst().first?.score ?? 0)
        let automatic = best.score >= settings.autoThreshold && margin >= settings.autoMargin
        let participant = best.score >= max(0.56, settings.suggestThreshold + 0.06) && margin >= 0.05
            && participants.contains { $0.caseInsensitiveCompare(speaker.name) == .orderedSame }
        guard automatic || participant else { return nil }
        return LiveSpeakerResolution(name: speaker.name, origin: .voiceprint, score: Double(best.score),
                                     newlyEnrolledSpeaker: false)
    }

    private func enroll(name: String, vector: [Float], speechMS: Int64, in library: Library) throws -> Bool {
        let existing = library.speakersByID.values.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        let speaker = existing ?? SpeakerRecord(
            id: "spk_auto_\(UUID().uuidString.prefix(8).lowercased())", name: name,
            isSelf: false, source: .localModel, updatedMS: DayTime.nowMS()
        )
        let model = VoiceprintService.modelName
        if let positives = library.positiveVectorsBySpeakerID[speaker.id], !positives.isEmpty {
            // Reject both unrelated speech and near-duplicates of any existing sample.
            let maxCosine = positives.map { Voiceprint.cosine(vector, $0) }.max() ?? 0
            guard maxCosine >= 0.48, maxCosine < 0.88 else { return false }
        }
        // Keep the quota check and both writes atomic, including on insert failure.
        var inserted = false
        try store.transaction {
            let count = try store.speakerSampleCounts(model: model)[speaker.id]?.enrolled ?? 0
            guard count < 5 else { return }
            try Task.checkCancellation()
            if existing == nil { try store.upsertSpeaker(speaker) }
            try store.addSpeakerEnrollment(speakerID: speaker.id, vector: vector, speechMS: speechMS, model: model)
            inserted = true
        }
        if inserted { invalidateCache() }
        return inserted
    }

    public func resolvePeerSpeaker(
        startMS: Int64, endMS: Int64, samples16k: [Float], activeParticipants: [String], autoLearn: Bool
    ) async -> LiveSpeakerResolution? {
        let currentSession = session
        let embedding: (vector: [Float], speechMS: Int64)?
        if samples16k.count < 16_000 || Task.isCancelled {
            embedding = nil
        } else if let extractor {
            embedding = try? await extractor(samples16k)
        } else if VoiceprintService.modelIsDownloaded {
            embedding = try? await voiceprintService.extractUtteranceVoiceprint(from: samples16k)
        } else {
            embedding = nil
        }

        // The meeting may have ended or a conflicting observation arrived during inference.
        guard currentSession == session, !Task.isCancelled else { return nil }
        let name = windowName(startMS: startMS, endMS: max(startMS, endMS))
        var enrolled = false
        if let (vector, speechMS) = embedding, vector.allSatisfy(\.isFinite), vector.contains(where: { $0 != 0 }),
           let library = try? library() {
            if let hit = match(vector, in: library, participants: activeParticipants) { return hit }
            if autoLearn, speechMS >= 2_200, let name {
                enrolled = (try? enroll(name: name, vector: vector, speechMS: speechMS, in: library)) ?? false
            }
        }
        guard let name else { return nil }
        return LiveSpeakerResolution(name: name, origin: .window, score: nil, newlyEnrolledSpeaker: enrolled)
    }
}
