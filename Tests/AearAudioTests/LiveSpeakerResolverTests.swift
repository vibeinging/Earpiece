import AVFoundation
import AearCore
@testable import AearAudio
import XCTest

final class LiveSpeakerResolverTests: XCTestCase {
    private func makeStore() throws -> Store {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return try Store(url: dir.appendingPathComponent("test.sqlite3"))
    }

    private func seed(_ store: Store, _ name: String, _ vector: [Float], isSelf: Bool = false) throws {
        try store.upsertSpeaker(SpeakerRecord(id: name, name: name, isSelf: isSelf, source: .manual, updatedMS: 1))
        try store.addSpeakerEnrollment(speakerID: name, vector: vector, speechMS: 3_000, model: VoiceprintService.modelName)
    }

    private func resolve(_ resolver: LiveSpeakerResolver, participants: [String] = [], learn: Bool = false,
                         frames: Int = 48_000) async -> LiveSpeakerResolution? {
        await resolver.resolvePeerSpeaker(startMS: 10_000, endMS: 13_000, samples16k: .init(repeating: 0.1, count: frames),
                                          activeParticipants: participants, autoLearn: learn)
    }

    func testCaptureSurvivesChunkAndLocaleRestartUntilStop() throws {
        let transcriber = LiveTranscriber()
        let now = DayTime.nowMS()
        transcriber.start(anchorMS: now - 300_000)
        defer { transcriber.stop() }
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: AudioSettings.pcmFormat, frameCapacity: 1_600))
        buffer.frameLength = 1_600
        let channel = try XCTUnwrap(buffer.floatChannelData?[0])
        channel.update(repeating: 0.25, count: 1_600)
        transcriber.feed(buffer)
        let end = DayTime.nowMS() + 1
        let expected = [Float](repeating: 0.25, count: 1_600)
        transcriber.start(anchorMS: end)
        XCTAssertEqual(transcriber.audioSamples16k(from: now - 100, to: end), expected)
        transcriber.updateLocale(Locale(identifier: "en-US"))
        XCTAssertEqual(transcriber.audioSamples16k(from: now - 100, to: end), expected)
        transcriber.stop()
        XCTAssertTrue(transcriber.audioSamples16k(from: now - 100, to: end).isEmpty)
    }

    func testCaptureDownsamples48kStereoToMono16k() throws {
        let transcriber = LiveTranscriber()
        transcriber.start()
        defer { transcriber.stop() }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800))
        buffer.frameLength = 4_800
        let channels = try XCTUnwrap(buffer.floatChannelData)
        for index in 0..<2 { channels[index].update(repeating: 0.25, count: 4_800) }
        let start = DayTime.nowMS() - 100
        transcriber.feed(buffer)
        let samples = transcriber.audioSamples16k(from: start, to: DayTime.nowMS() + 1)
        XCTAssertEqual(samples.count, 1_600)
        XCTAssertEqual(try XCTUnwrap(samples.last), 0.25, accuracy: 0.01)
        for _ in 0..<4 { transcriber.feed(buffer) }
        let total = transcriber.audioSamples16k(from: start, to: DayTime.nowMS() + 1)
        XCTAssertEqual(total.count, 8_000)
        XCTAssertEqual(try XCTUnwrap(total.last), 0.25, accuracy: 0.01)
    }

    func testWindowSlicesAcrossDroppedSilenceAndExpiresByWallTime() {
        let ring = LivePCMWindowBuffer()
        ring.append(wallStartMS: 1_000, samples: .init(repeating: 1, count: 160))
        ring.append(wallStartMS: 6_000, samples: .init(repeating: 2, count: 160))
        let expected = [Float](repeating: 1, count: 80) + [Float](repeating: 2, count: 80)
        XCTAssertEqual(ring.samples(from: 1_005, to: 6_005), expected)
        XCTAssertTrue(ring.samples(from: 1_010, to: 6_000).isEmpty)
        ring.append(wallStartMS: 9_000, samples: .init(repeating: 3, count: 160))
        XCTAssertEqual(ring.samples(from: 1_000).count, 320)
        XCTAssertEqual(ring.samples(from: 1_000, to: 999).count, 320)
        ring.append(wallStartMS: 35_995, samples: .init(repeating: 4, count: 160))
        XCTAssertEqual(ring.samples(from: 1_000, to: 1_010).count, 80)
        ring.clear()
        XCTAssertTrue(ring.samples(from: 35_995).isEmpty)
    }

    func testRingGrowthWrapAndOversizedPacket() {
        let ring = LivePCMWindowBuffer(retentionMS: 80)
        for i in 0..<300 {
            ring.append(wallStartMS: Int64(i), samples: .init(repeating: Float(i), count: 16))
        }
        XCTAssertEqual(ring.samples(from: 0), (220..<300).flatMap { Array(repeating: Float($0), count: 16) })
        ring.append(wallStartMS: 300, samples: (0..<1600).map(Float.init))
        XCTAssertEqual(ring.samples(from: 0), (320..<1600).map(Float.init))
    }

    func testExclusiveAppleEndDoesNotJumpToNextPacketAfterSilence() {
        var timeline = LiveStreamTimeline(sampleRate: 16_000)
        timeline.recordSubmission(frameCount: 16_000, wallStartMS: 1_000)
        timeline.recordSubmission(frameCount: 16_000, wallStartMS: 8_000)
        XCTAssertEqual(timeline.utteranceEndMS(1), 2_000)
        XCTAssertEqual(timeline.mapStreamOffsetToWallMS(1), 8_000)
        XCTAssertEqual(timeline.utteranceEndMS(1.5), 8_500)
    }

    func testExtractionFailureAndShortSpeechKeepWindowWithoutLearning() async throws {
        let store = try makeStore()
        let failing = LiveSpeakerResolver(store: store, extractor: { _ in throw VoiceprintService.Failure.speechTooShort })
        let brief = LiveSpeakerResolver(store: store, extractor: { _ in ([1, 0], 2_199) })
        for resolver in [failing, brief] {
            await resolver.recordWindowActiveSpeaker("Alice", atMS: 11_000)
            let result = await resolve(resolver, learn: true)
            XCTAssertEqual(result?.name, "Alice")
            XCTAssertEqual(result?.origin, .window)
            XCTAssertEqual(result?.newlyEnrolledSpeaker, false)
        }
        XCTAssertTrue(try store.speakers().isEmpty)
    }

    func testUtteranceTimingAndAudioLimits() {
        let old = LiveUtterance(startMS: 42, text: "hello", isFinal: true)
        XCTAssertEqual(old.endMS, 42)
        XCTAssertNil(old.speakerName)
        XCTAssertNil(old.speakerOrigin)
        var buffer = LiveTranscriber.SenseVoiceBuffer(finalSilenceMS: 450, draftIntervalMS: 750)
        let pcm = [Float](repeating: 0.1, count: 16_000) + [Float](repeating: 0, count: 7_200)
        let windows = pcm.withUnsafeBufferPointer { buffer.append($0, wallStartMS: 4_000) }
        XCTAssertEqual(windows.last?.endMS, 5_000)
        XCTAssertNil(VoiceprintService.utteranceAudio(.init(repeating: 0.1, count: 19_199)))
        XCTAssertNil(VoiceprintService.utteranceAudio(.init(repeating: 0, count: 48_000)))
        XCTAssertNil(VoiceprintService.utteranceAudio(pcm))
        XCTAssertEqual(VoiceprintService.utteranceAudio(.init(repeating: 0.001, count: 144_000))?.count, 128_000)
    }

    func testSelfExcludedAndPeerOverridesWindowAfterInvalidation() async throws {
        let store = try makeStore()
        try seed(store, "Self", [1, 0], isSelf: true)
        let resolver = LiveSpeakerResolver(store: store, extractor: { _ in ([1, 0], 3_000) })
        let first = await resolve(resolver)
        XCTAssertNil(first)
        try seed(store, "Alice", [1, 0])
        await resolver.invalidateCache()
        await resolver.recordWindowActiveSpeaker("Bob", atMS: 11_000)
        let match = await resolve(resolver, learn: true)
        XCTAssertEqual(match?.origin, .voiceprint)
        XCTAssertEqual(match?.name, "Alice")
        XCTAssertEqual(match?.newlyEnrolledSpeaker, false)
        XCTAssertEqual(try store.speakers().count, 2)
    }

    func testParticipantBoostRequiresMarginAndRespectsSettings() async throws {
        let store = try makeStore()
        try seed(store, "Alice", [0.6, 0.8])
        let resolver = LiveSpeakerResolver(store: store, extractor: { _ in ([1, 0], 3_000) })
        let ordinary = await resolve(resolver)
        XCTAssertNil(ordinary)
        let boosted = await resolve(resolver, participants: ["ALICE"])
        XCTAssertEqual(boosted?.name, "Alice")
        XCTAssertEqual(boosted?.score ?? 0, 0.6, accuracy: 0.001)
        await resolver.updateSettings(.init(suggestThreshold: 0.6))
        let strict = await resolve(resolver, participants: ["Alice"])
        XCTAssertNil(strict)
        try seed(store, "Bob", [0.59, 0.81])
        await resolver.updateSettings(.standard)
        let ambiguous = await resolve(resolver, participants: ["Alice"])
        XCTAssertNil(ambiguous)
    }

    func testWindowLookbackAndConflict() async throws {
        let resolver = LiveSpeakerResolver(store: try makeStore(), extractor: { _ in nil })
        await resolver.recordWindowActiveSpeaker("Alice", atMS: 7_500)
        let previous = await resolve(resolver)
        XCTAssertEqual(previous?.name, "Alice")
        await resolver.recordWindowActiveSpeaker(nil, atMS: 9_000)
        let cleared = await resolve(resolver)
        XCTAssertNil(cleared)
        await resolver.recordWindowActiveSpeaker(" Bob ", atMS: 9_600)
        let unique = await resolve(resolver)
        XCTAssertEqual(unique?.name, "Bob")
        XCTAssertEqual(unique?.origin, .window)
        await resolver.recordWindowActiveSpeaker("Carol", atMS: 13_400)
        let conflict = await resolve(resolver)
        XCTAssertNil(conflict)
        await resolver.recordWindowActiveSpeaker("Dave", atMS: 74_000)
        let expired = await resolve(resolver)
        XCTAssertNil(expired)
    }

    func testLearningQuotaAndCacheRefresh() async throws {
        let store = try makeStore()
        // Shared component gives distinct contexts a pairwise cosine of 0.64.
        // Disable automatic matches so even exact repeats reach the enrollment guard.
        let resolver = LiveSpeakerResolver(store: store, matcherSettings: .init(autoThreshold: 1.1)) { samples in
            var vector = [Float](repeating: 0, count: 8)
            vector[0] = 0.8
            let context = Int((samples[0] * 10).rounded())
            if context == 7 {
                vector[1] = 0.5
                vector[7] = Float(0.11).squareRoot() // cosine 0.94 with context 1
            } else {
                vector[context] = 0.6
            }
            return (vector, 2_200)
        }
        await resolver.recordWindowActiveSpeaker("Alice", atMS: 11_000)
        let disabled = await resolve(resolver)
        XCTAssertEqual(disabled?.newlyEnrolledSpeaker, false)
        XCTAssertTrue(try store.speakers().isEmpty)
        for (context, expected) in [(1, true), (1, false), (7, false), (2, true), (7, false),
                                    (3, true), (4, true), (5, true), (6, false)] {
            let result = await resolver.resolvePeerSpeaker(
                startMS: 10_000, endMS: 13_000, samples16k: .init(repeating: Float(context) / 10, count: 48_000),
                activeParticipants: [], autoLearn: true
            )
            XCTAssertEqual(result?.origin, .window)
            XCTAssertEqual(result?.newlyEnrolledSpeaker, expected, "context \(context)")
            await resolver.recordWindowActiveSpeaker("ALICE", atMS: 12_000)
        }
        let speakers = try store.speakers()
        XCTAssertEqual(speakers.count, 1)
        let peer = try XCTUnwrap(speakers.first)
        XCTAssertTrue(peer.id.hasPrefix("spk_auto_"))
        XCTAssertEqual(peer.source, .localModel)
        XCTAssertEqual(try store.speakerSampleCounts(model: VoiceprintService.modelName)[peer.id]?.enrolled, 5)
        await resolver.clearWindowHistory()
        await resolver.updateSettings(.standard)
        let hit = await resolve(resolver)
        XCTAssertEqual(hit?.origin, .voiceprint)
    }

    func testRejectsCrosstalkShortAudioAndSpeakerChange() async throws {
        let store = try makeStore()
        try seed(store, "Alice", [1, 0])
        let resolver = LiveSpeakerResolver(store: store, extractor: { _ in ([0.47, 0.883], 3_000) })
        await resolver.recordWindowActiveSpeaker("Alice", atMS: 10_000)
        let blocked = await resolve(resolver, learn: true)
        XCTAssertEqual(blocked?.origin, .window)
        XCTAssertEqual(blocked?.newlyEnrolledSpeaker, false)
        await resolver.recordWindowActiveSpeaker("Bob", atMS: 11_000)
        let changed = await resolve(resolver, learn: true)
        XCTAssertNil(changed)
        await resolver.clearWindowHistory()
        await resolver.recordWindowActiveSpeaker("Bob", atMS: 11_000)
        let short = await resolve(resolver, learn: true, frames: 15_999)
        XCTAssertEqual(short?.newlyEnrolledSpeaker, false)
        XCTAssertEqual(try store.speakerSamples().count, 1)
        XCTAssertEqual(try store.speakers().count, 1)
    }
}
