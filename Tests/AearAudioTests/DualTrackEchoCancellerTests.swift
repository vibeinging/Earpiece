import Accelerate
import AVFoundation
import AearAudio
import AearCore
import XCTest

final class DualTrackEchoCancellerTests: XCTestCase {
    private static let sr = 16_000

    /// Generates speech-like modulated multi-harmonic bursts (voiced syllables + pauses) so onset
    /// flux delay estimation and subband spectral power behave like real speech rather than static sine tones.
    private func makeSpeechLikeSignal(
        durationSeconds: Double,
        targetRMSDB: Double,
        baseFreq: Double,
        seedOffset: Double = 0
    ) -> [Float] {
        let count = Int(durationSeconds * Double(Self.sr))
        var out = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let t = Double(i) / Double(Self.sr)
            // Syllabic envelope (~3.5 Hz + irregular secondary modulation)
            let syll = max(0.0, sin(2.0 * .pi * 3.3 * t + seedOffset) + 0.35 * sin(2.0 * .pi * 1.4 * t + seedOffset * 1.7))
            let env = pow(min(1.0, syll), 1.4)
            // Pitch glide + formants across speech band (250 Hz .. 3200 Hz)
            let f0 = baseFreq * (1.0 + 0.14 * sin(2.0 * .pi * 2.1 * t + seedOffset))
            let wave = 0.55 * sin(2.0 * .pi * f0 * t)
                + 0.35 * sin(2.0 * .pi * (f0 * 2.7) * t + 0.4)
                + 0.25 * sin(2.0 * .pi * (f0 * 5.2) * t + 1.1)
                + 0.18 * sin(2.0 * .pi * (f0 * 8.5) * t + 2.3)
            out[i] = Float(env * wave)
        }
        // Normalize active samples to targetRMSDB
        var ms: Float = 0
        vDSP_measqv(out, 1, &ms, vDSP_Length(count))
        let currentRMS = sqrt(Double(ms) + 1e-12)
        let desiredRMS = pow(10.0, targetRMSDB / 20.0)
        var gain = Float(desiredRMS / currentRMS)
        vDSP_vsmul(out, 1, &gain, &out, 1, vDSP_Length(count))
        return out
    }

    /// Simulates a non-linear speakerphone + wireless mic acoustic echo path:
    /// +84 ms delay + soft-clipping + short exponential room tail at `echoAttenDB` below reference.
    private func makeEcho(from reference: [Float], delayMS: Double, echoAttenDB: Double) -> [Float] {
        let n = reference.count
        let delaySamples = Int((delayMS / 1000.0) * Double(Self.sr))
        let linearGain = Float(pow(10.0, echoAttenDB / 20.0))
        var out = [Float](repeating: 0, count: n)
        var reverb: Float = 0
        for i in 0..<n {
            let srcIdx = i - delaySamples
            let x: Float = (srcIdx >= 0 && srcIdx < n) ? reference[srcIdx] : 0
            // Soft non-linear speaker/HFP distortion + 2-tap room reflection
            let distorted = tanh(x * 1.8) * 0.72
            let reflIdx = srcIdx - 190 // ~12 ms early room reflection
            let refl: Float = (reflIdx >= 0 && reflIdx < n) ? reference[reflIdx] * 0.25 : 0
            reverb = 0.28 * reverb + (distorted + refl) * 0.72
            out[i] = reverb * linearGain
        }
        return out
    }

    private func rmsDB(_ samples: [Float], from startSec: Double, to endSec: Double) -> Double {
        let i0 = max(0, min(samples.count, Int(startSec * Double(Self.sr))))
        let i1 = max(i0 + 1, min(samples.count, Int(endSec * Double(Self.sr))))
        var ms: Float = 0
        samples.withUnsafeBufferPointer {
            vDSP_measqv($0.baseAddress! + i0, 1, &ms, vDSP_Length(i1 - i0))
        }
        return 10.0 * log10(Double(ms) + 1e-12)
    }

    func testOfflineCancellerSuppressesBluetoothLagSpeakerphoneEcho() {
        let ref = makeSpeechLikeSignal(durationSeconds: 6.0, targetRMSDB: -20.0, baseFreq: 185, seedOffset: 0.3)
        let mic = makeEcho(from: ref, delayMS: 84.0, echoAttenDB: -24.0)

        let rawDB = rmsDB(mic, from: 0.5, to: 5.5)
        let cleaned = DualTrackEchoCanceller.cleanOffline(mic: mic, reference: ref)
        XCTAssertEqual(cleaned.count, mic.count)
        XCTAssertTrue(cleaned.allSatisfy(\.isFinite))

        let cleanDB = rmsDB(cleaned, from: 0.5, to: 5.5)
        let attenuation = rawDB - cleanDB
        XCTAssertGreaterThanOrEqual(
            attenuation, 18.0,
            "Expected >= 18 dB echo suppression on +84ms non-linear speakerphone echo; raw=\(rawDB) dB, clean=\(cleanDB) dB"
        )
        XCTAssertLessThan(cleanDB, -62.0)
    }

    func testOfflineCancellerPreservesNearEndSoloAndDoubleTalkSpeech() {
        // 10s call:
        // [0..3s]: peer solo -> echo only
        // [3..6s]: near-end user solo (peer silent)
        // [6..9s]: double-talk (user -34 dBFS + peer -22 dBFS bleeding at -46 dBFS)
        let totalSamples = 10 * Self.sr
        let peerSpeech = makeSpeechLikeSignal(durationSeconds: 10.0, targetRMSDB: -22.0, baseFreq: 190, seedOffset: 0.5)
        let userSpeech = makeSpeechLikeSignal(durationSeconds: 10.0, targetRMSDB: -34.0, baseFreq: 135, seedOffset: 2.1)

        var ref = [Float](repeating: 0, count: totalSamples)
        var trueUser = [Float](repeating: 0, count: totalSamples)
        for i in 0..<(3 * Self.sr) { ref[i] = peerSpeech[i] }
        for i in (3 * Self.sr)..<(6 * Self.sr) { trueUser[i] = userSpeech[i] }
        for i in (6 * Self.sr)..<(9 * Self.sr) {
            ref[i] = peerSpeech[i]
            trueUser[i] = userSpeech[i]
        }

        let echo = makeEcho(from: ref, delayMS: 84.0, echoAttenDB: -24.0)
        var mic = [Float](repeating: 0, count: totalSamples)
        for i in 0..<totalSamples { mic[i] = trueUser[i] + echo[i] }

        let cleaned = DualTrackEchoCanceller.cleanOffline(mic: mic, reference: ref)

        // Peer solo suppressed strongly
        let peerSoloRaw = rmsDB(mic, from: 0.4, to: 2.8)
        let peerSoloClean = rmsDB(cleaned, from: 0.4, to: 2.8)
        XCTAssertGreaterThanOrEqual(peerSoloRaw - peerSoloClean, 18.0)

        // Near-end solo preserved (< 1.0 dB loss)
        let soloTrueDB = rmsDB(trueUser, from: 3.3, to: 5.7)
        let soloCleanDB = rmsDB(cleaned, from: 3.3, to: 5.7)
        XCTAssertLessThanOrEqual(abs(soloCleanDB - soloTrueDB), 1.0)

        // Double-talk user speech preserved within 2.5 dB
        let dtTrueDB = rmsDB(trueUser, from: 6.3, to: 8.7)
        let dtCleanDB = rmsDB(cleaned, from: 6.3, to: 8.7)
        XCTAssertLessThanOrEqual(
            abs(dtCleanDB - dtTrueDB), 2.5,
            "Double-talk user speech must be preserved; true=\(dtTrueDB) dB, clean=\(dtCleanDB) dB"
        )
    }

    func testStreamingProcessSuppressesEchoAndPreservesNearEndSolo() throws {
        // 8s stream: [0..5s] peer solo echo (+84ms), [5..8s] user solo
        let totalSamples = 8 * Self.sr
        let peerFull = makeSpeechLikeSignal(durationSeconds: 5.0, targetRMSDB: -20.0, baseFreq: 185, seedOffset: 0.2)
        let userFull = makeSpeechLikeSignal(durationSeconds: 3.0, targetRMSDB: -34.0, baseFreq: 130, seedOffset: 1.9)

        var ref = [Float](repeating: 0, count: totalSamples)
        var user = [Float](repeating: 0, count: totalSamples)
        for i in 0..<peerFull.count { ref[i] = peerFull[i] }
        for i in 0..<userFull.count { user[5 * Self.sr + i] = userFull[i] }

        let echo = makeEcho(from: ref, delayMS: 84.0, echoAttenDB: -24.0)
        var mic = [Float](repeating: 0, count: totalSamples)
        for i in 0..<totalSamples { mic[i] = user[i] + echo[i] }

        let canceller = DualTrackEchoCanceller()
        let chunkLen = 1_600 // 100 ms packets matching AudioRecorder live cadence
        let format = AudioSettings.pcmFormat
        let micBuf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(chunkLen)))
        let refBuf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(chunkLen)))

        var out: [Float] = []
        out.reserveCapacity(totalSamples)
        var pos = 0
        while pos < totalSamples {
            let n = min(chunkLen, totalSamples - pos)
            micBuf.frameLength = AVAudioFrameCount(n)
            refBuf.frameLength = AVAudioFrameCount(n)
            let mPtr = micBuf.floatChannelData![0]
            let rPtr = refBuf.floatChannelData![0]
            for i in 0..<n {
                mPtr[i] = mic[pos + i]
                rPtr[i] = ref[pos + i]
            }
            let cleanedBuf = canceller.process(mic: micBuf, reference: refBuf)
            XCTAssertEqual(Int(cleanedBuf.frameLength), n)
            let cPtr = cleanedBuf.floatChannelData![0]
            out.append(contentsOf: UnsafeBufferPointer(start: cPtr, count: n))
            pos += n
        }

        // After 1s convergence, [1.5..4.8s] echo attenuated >= 15 dB
        let rawEchoDB = rmsDB(mic, from: 1.5, to: 4.8)
        let cleanEchoDB = rmsDB(out, from: 1.5, to: 4.8)
        XCTAssertGreaterThanOrEqual(
            rawEchoDB - cleanEchoDB, 15.0,
            "Streaming echo attenuation too weak: raw=\(rawEchoDB), clean=\(cleanEchoDB)"
        )

        // Near-end solo [5.4..7.8s] preserved (< 1.0 dB loss)
        let rawUserDB = rmsDB(user, from: 5.4, to: 7.8)
        let cleanUserDB = rmsDB(out, from: 5.4, to: 7.8)
        XCTAssertLessThanOrEqual(abs(cleanUserDB - rawUserDB), 1.0)
    }

    func testClauseLevelEchoTrimmingAndLiveDualTrackDedup() {
        // Offline clause-level stripping on fused "[对方回声 + 我回复]" segment
        let right = [
            TranscribedSegment(startMS: 10_000, endMS: 18_000, text: "我也没啥可再说的，我去写文字。"),
            TranscribedSegment(startMS: 25_000, endMS: 33_000, text: "没事，这块我觉得OK了，这个先不调了。"),
        ]
        let left = [
            // Mixed prefix echo + user reply
            TranscribedSegment(
                startMS: 10_050, endMS: 23_000,
                text: "我也没啥可再说的，我去写文字。啊，我觉得我们这样不要改了，抓紧时间捏起来。"
            ),
            // Mixed user speech + suffix echo
            TranscribedSegment(
                startMS: 21_000, endMS: 33_000,
                text: "哎，写着吧，我要去捏我的网站了。没事，这块我觉得OK了，这个先不调了。"
            ),
            // Pure echo -> drop
            TranscribedSegment(startMS: 25_100, endMS: 32_900, text: "没事，这块我觉得OK了，这个先不调了。"),
            // Pure user speech -> keep untouched
            TranscribedSegment(startMS: 35_000, endMS: 38_000, text: "可以，你把文字写完我发你网址。"),
        ]

        let filtered = SpeechEngine.filterDualTrackLeftChannel(left: left, right: right)
        XCTAssertEqual(filtered.droppedEchoCount, 1)
        XCTAssertEqual(filtered.kept.count, 3)
        XCTAssertEqual(filtered.kept[0].text, "啊，我觉得我们这样不要改了，抓紧时间捏起来。")
        XCTAssertGreaterThan(filtered.kept[0].startMS, 10_050)
        XCTAssertEqual(filtered.kept[1].text, "哎，写着吧，我要去捏我的网站了。")
        XCTAssertLessThan(filtered.kept[1].endMS, 33_000)
        XCTAssertEqual(filtered.kept[2].text, "可以，你把文字写完我发你网址。")

        // Live cross-track echo dedup
        let peerLive = [
            LiveUtterance(startMS: 10_000, text: "我也没啥可再说的，我去写文字。", isFinal: true, track: .peer, endMS: 15_000),
        ]
        let meLive = [
            LiveUtterance(startMS: 10_100, text: "我也没啥可再说的，我去写文字。", isFinal: true, track: .me, endMS: 15_100),
            LiveUtterance(
                startMS: 10_200,
                text: "我也没啥可再说的，我去写文字。我觉得我们不要改了。",
                isFinal: true,
                track: .me,
                endMS: 18_000
            ),
            LiveUtterance(startMS: 20_000, text: "好，那就先这样。", isFinal: false, track: .me, endMS: 22_000),
        ]
        let cleanedLive = SpeechEngine.filterLiveDualTrackEcho(me: meLive, peer: peerLive)
        XCTAssertEqual(cleanedLive.count, 2)
        XCTAssertEqual(cleanedLive[0].text, "我觉得我们不要改了。")
        XCTAssertEqual(cleanedLive[1].text, "好，那就先这样。")
    }
}
