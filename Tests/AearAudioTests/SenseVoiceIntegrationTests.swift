import AearCore
@testable import AearAudio
import XCTest

final class SenseVoiceIntegrationTests: XCTestCase {
    func testNonSpeechBoundaries() {
        func rejects(_ text: String, _ tag: String?, _ probability: Float, language: String? = "zh") -> Bool {
            SenseVoiceService.isNonSpeechHallucination(
                text: text, detectedLanguage: language, topEventTag: tag, topEventProbability: probability
            )
        }
        XCTAssertTrue(rejects("一段很长的幻觉文本", nil, 0, language: "nospeech"))
        for tag in ["BGM", "Cough", "Sneeze", "Breath", "Applause", "Cry"] {
            XCTAssertTrue(rejects("嗯， 好！啊…", tag, 0.72))
            XCTAssertFalse(rejects("OK", tag, Float(0.72).nextDown))
            XCTAssertFalse(rejects("继续开会。", tag, 1))
        }
        XCTAssertFalse(rejects("嗯", "Speech", 1))
        XCTAssertFalse(rejects("嗯", "Laughter", 1))
        XCTAssertFalse(rejects("嗯", nil, 1, language: nil))
    }

    func testLongSamplesPreferQuietValleyAndPreserveEverySample() throws {
        let rate = 16_000
        var samples = [Float](repeating: 0.5, count: 67 * rate + 17)
        let valley = (22 * rate - 160)..<(22 * rate + 160)
        samples.replaceSubrange(valley, with: repeatElement(0, count: valley.count))
        let ranges = SenseVoiceService.splitLongSamples(samples)
        XCTAssertEqual(try XCTUnwrap(ranges.first).upperBound, 22 * rate)
        var next = 0
        for range in ranges {
            XCTAssertEqual(range.lowerBound, next)
            XCTAssertTrue((1...25 * rate).contains(range.count))
            next = range.upperBound
        }
        XCTAssertEqual(next, samples.count)
    }

    func testSplitThresholdAndCustomRate() {
        XCTAssertTrue(SenseVoiceService.splitLongSamples([]).isEmpty)
        let samples = [Float](repeating: 0, count: 2800)
        XCTAssertEqual(SenseVoiceService.splitLongSamples(samples, sampleRate: 100), [samples.indices])
        let ranges = SenseVoiceService.splitLongSamples(samples + [0], sampleRate: 100)
        XCTAssertEqual(ranges.count, 2)
        XCTAssertTrue(ranges.allSatisfy { $0.count <= 2500 })
        XCTAssertEqual(SenseVoiceService.splitLongSamples([1, 2, 3], sampleRate: 2, maxSeconds: 1), [0..<2, 2..<3])
        XCTAssertTrue(SenseVoiceService.splitLongSamples(samples, sampleRate: 0).isEmpty)
    }

    func testOfflineMergeIsStrictAndLongWindowUsesPause() {
        let windows = SpeechEngine.senseVoiceWindows(
            speech: [
                SpeechSpan(startMS: 1_319, endMS: 2_000), SpeechSpan(startMS: 100, endMS: 1_000),
                SpeechSpan(startMS: 2_320, endMS: 32_000)
            ],
            pauses: [PauseSpan(startMS: 20_000, endMS: 20_500)],
            durationMS: 33_000, skipsSilent: true, mergeGapMS: 320
        )
        XCTAssertEqual(windows.map { $0.startMS }, [100, 2_320, 20_250])
        XCTAssertEqual(windows.map { $0.endMS }, [2_000, 20_250, 32_000])
        XCTAssertTrue(SpeechEngine.senseVoiceWindows(speech: [], pauses: [], durationMS: 500, skipsSilent: true).isEmpty)
    }

    func testEngineKindRoundTrip() throws {
        let data = try JSONEncoder().encode(SpeechEngineKind.senseVoice)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "\"senseVoice\"")
        XCTAssertEqual(try JSONDecoder().decode(SpeechEngineKind.self, from: data), .senseVoice)
        XCTAssertEqual(SpeechEngineKind.senseVoice.displayName, "SenseVoice Small")
    }

    func testDynamicSelectionAndGlossaryAcrossQueueCopiesAndLive() {
        let engine = SpeechEngine()
        let queued = engine
        let live = LiveTranscriber()
        for backend in [LocalASRBackend.autoSenseVoice, .appleSystem, .autoSenseVoice] {
            engine.setASRBackend(backend)
            live.updateASRBackend(backend)
            XCTAssertFalse(queued.usesSenseVoice(modelDownloaded: false))
            XCTAssertFalse(live.usesSenseVoice(modelDownloaded: false))
            XCTAssertEqual(queued.usesSenseVoice(modelDownloaded: true), backend == .autoSenseVoice)
            XCTAssertEqual(live.usesSenseVoice(modelDownloaded: true), backend == .autoSenseVoice)
            XCTAssertFalse(live.isActive)
        }
        for term in ["VexDB", "VEXDB"] {
            let glossary = GlossaryCorrector(terms: [term])
            engine.setGlossaryCorrector(glossary)
            live.updateGlossaryCorrector(glossary)
            XCTAssertEqual(queued.currentCorrector.correct("vexdb"), term)
            XCTAssertEqual(live.currentCorrector.correct("vexdb"), term)
        }
        XCTAssertTrue(SpeechEngine(kind: .senseVoice).usesSenseVoice(modelDownloaded: false))
        XCTAssertFalse(SpeechEngine(kind: .speechTranscriber).usesSenseVoice(modelDownloaded: true))
    }

    func testLiveDraftFinalAndWallClockAcrossPackets() {
        var buffer = LiveTranscriber.SenseVoiceBuffer(finalSilenceMS: 450, draftIntervalMS: 750)
        func feed(_ count: Int, _ level: Float, _ start: Int64) -> [LiveTranscriber.SenseVoiceBuffer.Window] {
            [Float](repeating: level, count: count).withUnsafeBufferPointer { buffer.append($0, wallStartMS: start) }
        }
        XCTAssertTrue(feed(16_000, 0, 0).isEmpty)
        XCTAssertTrue(feed(11_999, 0.1, 1_000).isEmpty)
        let draft = feed(1, 0.1, 1_750)
        XCTAssertEqual(draft.map(\.isFinal), [false])
        XCTAssertEqual(draft.first?.startMS, 1_000)
        XCTAssertTrue(feed(7_199, 0, 1_750).isEmpty)
        let final = feed(1, 0, 2_200)
        XCTAssertEqual(final.map(\.isFinal), [true])
        XCTAssertEqual(final.first?.startMS, 1_000)
        XCTAssertEqual(final.first?.samples.count, 19_200)
        XCTAssertTrue(feed(8_000, 0, 2_200).isEmpty)
        XCTAssertEqual(feed(12_000, 0.1, 8_000).first?.startMS, 8_000)
    }

    func testContinuousSpeechFinalizesAtTwentySecondsAndKeepsRemainder() {
        var buffer = LiveTranscriber.SenseVoiceBuffer()
        let windows = [Float](repeating: 0.1, count: 332_000).withUnsafeBufferPointer {
            buffer.append($0, wallStartMS: 10_000)
        }
        let finals = windows.filter(\.isFinal)
        XCTAssertEqual(finals.map { $0.samples.count }, [320_000])
        XCTAssertEqual(windows.last?.startMS, 30_000)
        XCTAssertEqual(windows.last?.samples.count, 12_000)
    }

    func testMissingLocalModelSelectsAppleWithoutDownloading() async throws {
        try XCTSkipIf(SenseVoiceService.modelIsDownloaded, "保留本机已下载模型")
        let engine = SpeechEngine()
        let selected = await engine.defaultReportEngine()
        XCTAssertNotEqual(selected, .senseVoice)
        engine.setASRBackend(.appleSystem)
        let system = await engine.defaultReportEngine()
        XCTAssertEqual(selected, system)
        XCTAssertFalse(LiveTranscriber().usesSenseVoice(modelDownloaded: SenseVoiceService.modelIsDownloaded))
        XCTAssertFalse(SenseVoiceService.modelIsDownloaded)
    }

    func testEmptySamplesNeedNoModel() async throws {
        let result = try await SenseVoiceService.shared.transcribeSamples([])
        XCTAssertTrue(result.isNonSpeech)
        XCTAssertTrue(result.text.isEmpty)
    }

    func testPreprocessorPaddingAlignsToTracedLFRRemainder() {
        XCTAssertTrue(SenseVoiceService.padForPreprocessor([]).isEmpty)
        for length in [600, 4_400, 76_288, 76_400, 84_480, 129_536, 207_360] {
            let padded = SenseVoiceService.padForPreprocessor([Float](repeating: 0.1, count: length))
            XCTAssertGreaterThanOrEqual(padded.count, max(length, 4_400))
            XCTAssertEqual(padded.count % 960, 560, "length \(length) did not align to 560 mod 960")
        }
    }

    func testKanaHangulDetectionAndCollapsedEnglishHallucinationGuard() {
        XCTAssertTrue(SenseVoiceService.containsKanaOrHangul("う？"))
        XCTAssertTrue(SenseVoiceService.containsKanaOrHangul("が？"))
        XCTAssertTrue(SenseVoiceService.containsKanaOrHangul("안녕하세요"))
        XCTAssertEqual(SenseVoiceService.stripKanaAndHangul("测试うが"), "测试")
        XCTAssertFalse(SenseVoiceService.containsKanaOrHangul("L1哎，那看起来L5是level更高的，是吗？"))

        XCTAssertTrue(SenseVoiceService.looksLikeCollapsedEnglishHallucination("The.", sampleCount: 80_000))
        XCTAssertTrue(SenseVoiceService.looksLikeCollapsedEnglishHallucination("So.", sampleCount: 76_288))
        XCTAssertFalse(SenseVoiceService.looksLikeCollapsedEnglishHallucination("The.", sampleCount: 12_000))
        XCTAssertFalse(SenseVoiceService.looksLikeCollapsedEnglishHallucination("Let's review the release plan for tomorrow.", sampleCount: 80_000))
    }

    func testDefaultLiveBufferAndSegmentCoalescingBridgeClausePauses() {
        // Default live buffer (900ms silence) keeps a 600ms mid-sentence breath inside a single utterance.
        var buffer = LiveTranscriber.SenseVoiceBuffer()
        let firstHalf = [Float](repeating: 0.1, count: 16_000)
        let midPause = [Float](repeating: 0, count: 9_600) // 600 ms
        let secondHalf = [Float](repeating: 0.1, count: 16_000)
        let endSilence = [Float](repeating: 0, count: 14_400) // 900 ms
        let combined = firstHalf + midPause + secondHalf + endSilence
        let windows = combined.withUnsafeBufferPointer { buffer.append($0, wallStartMS: 1_000) }
        let finals = windows.filter(\.isFinal)
        XCTAssertEqual(finals.count, 1)
        XCTAssertEqual(finals.first?.startMS, 1_000)
        XCTAssertEqual(finals.first?.endMS, 3_600)

        // Offline coalescer merges short clause fragments separated by brief pauses while keeping distinct long turns separate.
        let fragmented = [
            TranscribedSegment(startMS: 10_000, endMS: 13_488, text: "哎，现在看他排队差不多要以10个小时。"),
            TranscribedSegment(startMS: 13_840, endMS: 16_048, text: "今天晚上9点了。"),
            TranscribedSegment(startMS: 19_000, endMS: 24_000, text: "下一段独立的话。"),
        ]
        let merged = SpeechEngine.coalesceFragmentedSegments(fragmented)
        XCTAssertEqual(merged.count, 2)
        XCTAssertEqual(merged[0].text, "哎，现在看他排队差不多要以10个小时，今天晚上9点了。")
        XCTAssertEqual(merged[0].endMS, 16_048)
        XCTAssertEqual(merged[1].text, "下一段独立的话。")

        // Incomplete dangling connector ("那个") bridges a 2.8s mid-sentence thinking pause.
        let dangling = [
            TranscribedSegment(startMS: 10_000, endMS: 18_432, text: "我们群里那个啥朱老师让对一下，就是我们那个那个视频那个。"),
            TranscribedSegment(startMS: 21_260, endMS: 23_036, text: "那个有看吗？"),
        ]
        let mergedDangling = SpeechEngine.coalesceFragmentedSegments(dangling)
        XCTAssertEqual(mergedDangling.count, 1)
        XCTAssertEqual(mergedDangling[0].text, "我们群里那个啥朱老师让对一下，就是我们那个那个视频那个，那个有看吗？")
    }
}
