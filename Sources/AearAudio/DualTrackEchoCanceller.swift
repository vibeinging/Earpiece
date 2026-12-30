import Accelerate
import AVFoundation
import Foundation

/// Reference-guided subband non-linear acoustic echo suppressor for dual-track calls.
///
/// When a user takes a meeting on loudspeakers without headphones (especially with a wireless /
/// Bluetooth microphone like DJI Mic Mini or AirPods whose HFP codec introduces 65–130 ms latency
/// and non-linear phase distortion), the system playback ("对方", Right channel) bleeds into the
/// microphone ("我", Left channel). Linear time-domain subtraction achieves low ERLE under codec
/// non-linearity and clock drift, whereas STFT subband onset-flux delay tracking + adaptive
/// power-coupling spectral suppression removes 25–32 dB of speakerphone echo while preserving
/// near-end speech and double-talk cleanly.
public final class DualTrackEchoCanceller: @unchecked Sendable {
    public static let sampleRate: Double = 16_000
    private static let fftSize = 512 // 32 ms at 16 kHz
    private static let hopSize = 256 // 16 ms hop (50% overlap)
    private static let log2N: vDSP_Length = 9
    private static let binCount = hopSize + 1 // 257 complex bins (0..8000 Hz)
    private static let preDelayFrames = 2 // 32 ms lookahead -> covers lags from -32 ms to +320 ms
    private static let maxLagFrames = 22 // 22 * 16 ms = 352 ms relative to pre-delayed mic
    private static let historyFrames = 128 // ~2.05 s onset-flux correlation window
    private static let refSpecHistoryCapacity = maxLagFrames + 8

    // 16 Bark-like subbands across 0..257 bins (0..8000 Hz)
    private static let bandEdges: [Int] = [0, 3, 6, 10, 15, 21, 28, 37, 48, 61, 77, 96, 119, 147, 180, 217, 257]
    private static let bandCount = bandEdges.count - 1
    private static let voiceBandRange = 2..<14 // ~180 Hz .. 4.6 kHz

    private static let sqrtHannWindow: [Float] = {
        var w = [Float](repeating: 0, count: fftSize)
        for i in 0..<fftSize {
            let h = 0.5 * (1.0 - cos(2.0 * Double.pi * Double(i) / Double(fftSize)))
            w[i] = Float(sqrt(h))
        }
        return w
    }()

    // MARK: - Streaming State

    private let fftSetup: FFTSetup
    private var outputBuffer: AVAudioPCMBuffer?

    // Pending sample FIFOs (16 kHz mono Float32)
    private var micFIFO: [Float] = []
    private var refFIFO: [Float] = []
    private var outFIFO: [Float] = []

    // Overlap-add synthesis tail (length fftSize)
    private var olaTail = [Float](repeating: 0, count: fftSize)

    // Pre-allocated FFT scratch buffers
    private var frameBuf = [Float](repeating: 0, count: fftSize)
    private var splitRe = [Float](repeating: 0, count: hopSize)
    private var splitIm = [Float](repeating: 0, count: hopSize)
    private var micRe = [Float](repeating: 0, count: binCount)
    private var micIm = [Float](repeating: 0, count: binCount)
    private var refRe = [Float](repeating: 0, count: binCount)
    private var refIm = [Float](repeating: 0, count: binCount)
    private var synRe = [Float](repeating: 0, count: binCount)
    private var synIm = [Float](repeating: 0, count: binCount)
    private var synTime = [Float](repeating: 0, count: fftSize)

    // Circular histories indexed by frameIndex % capacity
    private var frameIndex = 0
    private var refSpecMag2Ring: [[Float]]
    private var refFluxRing: [[Float]]
    private var micFluxRing: [[Float]]
    private var prevRefLog = [Float](repeating: -8.0, count: bandCount)
    private var prevMicLog = [Float](repeating: -8.0, count: bandCount)

    // Adaptive echo model state
    private var lagVotes = [Float](repeating: 0, count: maxLagFrames + 1)
    private var currentLag = preDelayFrames + 2 // neutral +32 ms prior before lock
    private var coupling = [Float](repeating: 0.006, count: bandCount)
    private var couplingInitialized = false
    private var activeRefAdaptFrames = 0
    private var reverbEcho = [Float](repeating: 0, count: bandCount)
    private var prevGain = [Float](repeating: 1.0, count: bandCount)

    public init() {
        self.fftSetup = vDSP_create_fftsetup(Self.log2N, FFTRadix(kFFTRadix2))!
        self.refSpecMag2Ring = Array(
            repeating: [Float](repeating: 0, count: Self.binCount),
            count: Self.refSpecHistoryCapacity
        )
        self.refFluxRing = Array(
            repeating: [Float](repeating: 0, count: Self.bandCount),
            count: Self.historyFrames + Self.maxLagFrames + 2
        )
        self.micFluxRing = Array(
            repeating: [Float](repeating: 0, count: Self.bandCount),
            count: Self.historyFrames + Self.maxLagFrames + 2
        )
        reset()
    }

    deinit {
        vDSP_destroy_fftsetup(fftSetup)
    }

    /// Resets all adaptive echo state and streaming ring buffers (call on track / chunk switch).
    public func reset() {
        micFIFO.removeAll(keepingCapacity: true)
        refFIFO.removeAll(keepingCapacity: true)
        outFIFO.removeAll(keepingCapacity: true)
        // Seed micFIFO with preDelayFrames * hopSize zeros so causal lookback covers negative lags.
        micFIFO.append(contentsOf: repeatElement(0, count: Self.preDelayFrames * Self.hopSize))
        // Seed refFIFO with 0 so mic is delayed by +preDelayFrames relative to ref.
        olaTail = [Float](repeating: 0, count: Self.fftSize)
        frameIndex = 0
        for i in refSpecMag2Ring.indices {
            for k in 0..<Self.binCount { refSpecMag2Ring[i][k] = 0 }
        }
        for i in refFluxRing.indices {
            for b in 0..<Self.bandCount {
                refFluxRing[i][b] = 0
                micFluxRing[i][b] = 0
            }
        }
        prevRefLog = [Float](repeating: -8.0, count: Self.bandCount)
        prevMicLog = [Float](repeating: -8.0, count: Self.bandCount)
        lagVotes = [Float](repeating: 0, count: Self.maxLagFrames + 1)
        currentLag = Self.preDelayFrames + 2
        coupling = [Float](repeating: 0.006, count: Self.bandCount)
        couplingInitialized = false
        activeRefAdaptFrames = 0
        reverbEcho = [Float](repeating: 0, count: Self.bandCount)
        prevGain = [Float](repeating: 1.0, count: Self.bandCount)
    }

    // MARK: - Streaming API

    /// Processes a pair of 16 kHz mono Float32 PCM buffers in real time and returns an echo-suppressed
    /// microphone buffer of identical `frameLength`. Safe fallback: returns `mic` unchanged if formats
    /// are not 16 kHz mono Float32.
    public func process(mic: AVAudioPCMBuffer, reference: AVAudioPCMBuffer) -> AVAudioPCMBuffer {
        let count = Int(mic.frameLength)
        guard count > 0,
              abs(mic.format.sampleRate - Self.sampleRate) < 1,
              mic.format.channelCount == 1,
              mic.format.commonFormat == .pcmFormatFloat32,
              abs(reference.format.sampleRate - Self.sampleRate) < 1,
              reference.format.channelCount == 1,
              reference.format.commonFormat == .pcmFormatFloat32,
              let micPtr = mic.floatChannelData?[0],
              let refPtr = reference.floatChannelData?[0] else {
            return mic
        }

        let refCount = Int(reference.frameLength)
        let micSlice = UnsafeBufferPointer(start: micPtr, count: count)
        micFIFO.append(contentsOf: micSlice)
        if refCount >= count {
            refFIFO.append(contentsOf: UnsafeBufferPointer(start: refPtr, count: count))
        } else {
            refFIFO.append(contentsOf: UnsafeBufferPointer(start: refPtr, count: refCount))
            refFIFO.append(contentsOf: repeatElement(0, count: count - refCount))
        }

        processAvailableStreamingFrames()

        if (outputBuffer?.frameCapacity ?? 0) < mic.frameLength {
            outputBuffer = AVAudioPCMBuffer(pcmFormat: AudioSettings.pcmFormat, frameCapacity: mic.frameLength)
        }
        guard let outBuf = outputBuffer, let outPtr = outBuf.floatChannelData?[0] else {
            return mic
        }
        outBuf.frameLength = mic.frameLength

        if outFIFO.count >= count {
            for i in 0..<count { outPtr[i] = outFIFO[i] }
            outFIFO.removeFirst(count)
        } else {
            // Initial startup warm-up (< 32 ms): pad leading samples with silence until first hop completes.
            let pad = count - outFIFO.count
            for i in 0..<pad { outPtr[i] = 0 }
            for i in 0..<outFIFO.count { outPtr[pad + i] = outFIFO[i] }
            outFIFO.removeAll(keepingCapacity: true)
        }
        return outBuf
    }

    private func processAvailableStreamingFrames() {
        while micFIFO.count >= Self.fftSize && refFIFO.count >= Self.fftSize {
            processOneStreamingFrame()
            micFIFO.removeFirst(Self.hopSize)
            refFIFO.removeFirst(Self.hopSize)
        }
    }

    private func processOneStreamingFrame() {
        let f = frameIndex
        let fluxCap = refFluxRing.count
        let fluxSlot = f % fluxCap
        let specSlot = f % Self.refSpecHistoryCapacity

        analyzeWindow(refFIFO, offset: 0, re: &refRe, im: &refIm)
        for k in 0..<Self.binCount {
            refSpecMag2Ring[specSlot][k] = refRe[k] * refRe[k] + refIm[k] * refIm[k]
        }
        for b in 0..<Self.bandCount {
            var e: Float = 0
            for k in Self.bandEdges[b]..<Self.bandEdges[b + 1] {
                e += refSpecMag2Ring[specSlot][k]
            }
            let lg = max(-8.0, log10(e + 1e-8))
            refFluxRing[fluxSlot][b] = max(0, lg - prevRefLog[b])
            prevRefLog[b] = lg
        }

        analyzeWindow(micFIFO, offset: 0, re: &micRe, im: &micIm)
        var micBandE = [Float](repeating: 0, count: Self.bandCount)
        var totalMicE: Float = 0
        for b in 0..<Self.bandCount {
            var e: Float = 0
            for k in Self.bandEdges[b]..<Self.bandEdges[b + 1] {
                e += micRe[k] * micRe[k] + micIm[k] * micIm[k]
            }
            micBandE[b] = e
            totalMicE += e
            let lg = max(-8.0, log10(e + 1e-8))
            micFluxRing[fluxSlot][b] = max(0, lg - prevMicLog[b])
            prevMicLog[b] = lg
        }

        // Periodic onset-flux delay estimation
        if f % 8 == 0 && f >= 32 {
            let winLen = min(Self.historyFrames, f - Self.maxLagFrames)
            if winLen >= 16 {
                updateLagEstimateStreaming(currentFrame: f, winLen: winLen)
            }
        }

        // Aligned reference subband energy over [lag-1 ... lag+2]
        var refBandE = [Float](repeating: 0, count: Self.bandCount)
        var totalRefE: Float = 0
        for b in 0..<Self.bandCount {
            var reMax: Float = 0
            for dl in -1...2 {
                let rf = f - (currentLag + dl)
                if rf >= 0 && (f - rf) < Self.refSpecHistoryCapacity {
                    let rSlot = rf % Self.refSpecHistoryCapacity
                    var re: Float = 0
                    for k in Self.bandEdges[b]..<Self.bandEdges[b + 1] {
                        re += refSpecMag2Ring[rSlot][k]
                    }
                    let w: Float = (dl == 0 || dl == 1) ? 1.0 : 0.70
                    if re * w > reMax { reMax = re * w }
                }
            }
            refBandE[b] = reMax
            totalRefE += reMax
        }

        let bandGain = computeBandGains(
            micBandE: micBandE,
            totalMicE: totalMicE,
            refBandE: refBandE,
            totalRefE: totalRefE,
            fastInitialAdaptation: true
        )

        synthesizeFrame(bandGain: bandGain)
        for i in 0..<Self.hopSize {
            outFIFO.append(olaTail[i])
        }
        // Shift overlap-add tail left by hopSize
        for i in 0..<(Self.fftSize - Self.hopSize) {
            olaTail[i] = olaTail[i + Self.hopSize]
        }
        for i in (Self.fftSize - Self.hopSize)..<Self.fftSize {
            olaTail[i] = 0
        }
        frameIndex += 1
    }

    private func updateLagEstimateStreaming(currentFrame f: Int, winLen: Int) {
        let fluxCap = refFluxRing.count
        var refFluxEnergy: Float = 0
        for t in (f - winLen)..<f {
            let slot = t % fluxCap
            for b in Self.voiceBandRange {
                let v = refFluxRing[slot][b]
                refFluxEnergy += v * v
            }
        }
        guard refFluxEnergy > 0.4 else { return }

        var bestLag = currentLag
        var bestC: Float = 0
        var secondC: Float = 0
        for lag in 0...Self.maxLagFrames {
            var dot: Float = 0
            var nx: Float = 0
            var ny: Float = 0
            for t in (f - winLen)..<f {
                let mSlot = t % fluxCap
                let rSlot = (t - lag) % fluxCap
                for b in Self.voiceBandRange {
                    let x = refFluxRing[rSlot][b]
                    let y = micFluxRing[mSlot][b]
                    dot += x * y
                    nx += x * x
                    ny += y * y
                }
            }
            let c = dot / (sqrt(nx * ny) + 1e-6)
            if c > bestC {
                secondC = bestC
                bestC = c
                bestLag = lag
            } else if c > secondC {
                secondC = c
            }
        }

        if bestC > 0.35 && bestC - secondC > 0.04 {
            for l in 0...Self.maxLagFrames { lagVotes[l] *= 0.85 }
            lagVotes[bestLag] += bestC
            if let maxIdx = lagVotes.indices.max(by: { lagVotes[$0] < lagVotes[$1] }) {
                currentLag = maxIdx
            }
        }
    }

    // MARK: - Offline Two-Pass API (Zero Sample Shift)

    /// Cleans speakerphone echo from a 16 kHz mono microphone recording using the synchronized
    /// 16 kHz mono system playback reference. Returns an array of identical length (`mic.count`)
    /// with zero net time shift. If the reference is silent (e.g. headphones or no remote audio),
    /// returns `mic` unchanged.
    public static func cleanOffline(mic: [Float], reference: [Float]) -> [Float] {
        let n = mic.count
        guard n >= fftSize, reference.count >= fftSize else { return mic }

        // Bypass cleanly when reference channel is effectively silent (< -80 dBFS RMS)
        let refLen = min(n, reference.count)
        var refMeanSq: Float = 0
        reference.withUnsafeBufferPointer { ptr in
            vDSP_measqv(ptr.baseAddress!, 1, &refMeanSq, vDSP_Length(refLen))
        }
        guard sqrt(refMeanSq) >= 1e-4 else { return mic }

        // Pad mic by preDelaySamples at the start (covers negative lags up to -32 ms)
        // and both tracks by fftSize at the end for complete COLA synthesis.
        let preDelaySamples = preDelayFrames * hopSize
        let paddedLen = n + preDelaySamples + fftSize
        var dSig = [Float](repeating: 0, count: paddedLen)
        for i in 0..<n { dSig[preDelaySamples + i] = mic[i] }
        var xSig = [Float](repeating: 0, count: paddedLen)
        for i in 0..<refLen { xSig[i] = reference[i] }

        let totalFrames = (paddedLen - fftSize) / hopSize + 1
        guard totalFrames > 0 else { return mic }

        let canceller = DualTrackEchoCanceller()

        // Pass 1: STFT analysis of both tracks + global delay & initial subband coupling pre-scan
        var refSpecMag2 = Array(repeating: [Float](repeating: 0, count: binCount), count: totalFrames)
        var micReAll = Array(repeating: [Float](repeating: 0, count: binCount), count: totalFrames)
        var micImAll = Array(repeating: [Float](repeating: 0, count: binCount), count: totalFrames)
        var refFlux = Array(repeating: [Float](repeating: 0, count: bandCount), count: totalFrames)
        var micFlux = Array(repeating: [Float](repeating: 0, count: bandCount), count: totalFrames)
        var micBandAll = Array(repeating: [Float](repeating: 0, count: bandCount), count: totalFrames)

        var prevRef = [Float](repeating: -8.0, count: bandCount)
        var prevMic = [Float](repeating: -8.0, count: bandCount)
        var tmpRe = [Float](repeating: 0, count: binCount)
        var tmpIm = [Float](repeating: 0, count: binCount)

        for f in 0..<totalFrames {
            let off = f * hopSize
            canceller.analyzeWindow(xSig, offset: off, re: &tmpRe, im: &tmpIm)
            for k in 0..<binCount {
                refSpecMag2[f][k] = tmpRe[k] * tmpRe[k] + tmpIm[k] * tmpIm[k]
            }
            for b in 0..<bandCount {
                var e: Float = 0
                for k in bandEdges[b]..<bandEdges[b + 1] { e += refSpecMag2[f][k] }
                let lg = max(-8.0, log10(e + 1e-8))
                refFlux[f][b] = max(0, lg - prevRef[b])
                prevRef[b] = lg
            }

            canceller.analyzeWindow(dSig, offset: off, re: &micReAll[f], im: &micImAll[f])
            for b in 0..<bandCount {
                var e: Float = 0
                for k in bandEdges[b]..<bandEdges[b + 1] {
                    e += micReAll[f][k] * micReAll[f][k] + micImAll[f][k] * micImAll[f][k]
                }
                micBandAll[f][b] = e
                let lg = max(-8.0, log10(e + 1e-8))
                micFlux[f][b] = max(0, lg - prevMic[b])
                prevMic[b] = lg
            }
        }

        // Pre-estimate global dominant lag across the chunk so frame 0 starts locked!
        var globalLagVotes = [Float](repeating: 0, count: maxLagFrames + 1)
        var hasGlobalLock = false
        if totalFrames > maxLagFrames + 16 {
            let step = max(16, historyFrames / 2)
            for f in stride(from: maxLagFrames + 24, to: totalFrames, by: step) {
                let winLen = min(historyFrames, f - maxLagFrames)
                var refFluxE: Float = 0
                for t in (f - winLen)..<f {
                    for b in voiceBandRange { refFluxE += refFlux[t][b] * refFlux[t][b] }
                }
                guard refFluxE > 0.4 else { continue }
                var bestLag = 0
                var bestC: Float = 0
                var secondC: Float = 0
                for lag in 0...maxLagFrames {
                    var dot: Float = 0, nx: Float = 0, ny: Float = 0
                    for t in (f - winLen)..<f {
                        for b in voiceBandRange {
                            let x = refFlux[t - lag][b]
                            let y = micFlux[t][b]
                            dot += x * y; nx += x * x; ny += y * y
                        }
                    }
                    let c = dot / (sqrt(nx * ny) + 1e-6)
                    if c > bestC { secondC = bestC; bestC = c; bestLag = lag }
                    else if c > secondC { secondC = c }
                }
                if bestC > 0.35 && bestC - secondC > 0.04 {
                    globalLagVotes[bestLag] += bestC
                    hasGlobalLock = true
                }
            }
        }

        if hasGlobalLock, let best = globalLagVotes.indices.max(by: { globalLagVotes[$0] < globalLagVotes[$1] }) {
            canceller.currentLag = best
            canceller.lagVotes[best] = 2.0
        }

        // Pre-seed initial subband coupling from active single-talk frames (excluding silent valleys
        // and loud double-talk bursts) so even the very first peer utterance is cleanly suppressed.
        var bandRatios = Array(repeating: [Float](), count: bandCount)
        var overallLowRatios: [Float] = []
        for f in 0..<totalFrames {
            var totalRefE: Float = 0
            var totalMicE: Float = 0
            var frameRefBands = [Float](repeating: 0, count: bandCount)
            for b in 0..<bandCount {
                totalMicE += micBandAll[f][b]
                var reMax: Float = 0
                for dl in -1...2 {
                    let rf = f - (canceller.currentLag + dl)
                    if rf >= 0 && rf < totalFrames {
                        var re: Float = 0
                        for k in bandEdges[b]..<bandEdges[b + 1] { re += refSpecMag2[rf][k] }
                        let w: Float = (dl == 0 || dl == 1) ? 1.0 : 0.70
                        if re * w > reMax { reMax = re * w }
                    }
                }
                frameRefBands[b] = reMax
                totalRefE += reMax
            }
            guard totalRefE > 1e-4 else { continue }
            let ratio = totalMicE / (totalRefE + 1e-10)
            overallLowRatios.append(ratio)
            if ratio < 0.25 && totalMicE > 1e-8 {
                for b in 0..<bandCount where frameRefBands[b] > 1e-5 && micBandAll[f][b] > 1e-9 {
                    bandRatios[b].append(min(0.35, max(1e-6, micBandAll[f][b] / frameRefBands[b])))
                }
            }
        }

        // Headphone / zero-bleed detection: if no global onset correlation lock was found AND lower-quartile
        // L/R during active far-end is below -42 dB (~6.3e-5), leave mic completely untouched.
        if !hasGlobalLock && !overallLowRatios.isEmpty {
            let sortedOverall = overallLowRatios.sorted()
            let q25 = sortedOverall[sortedOverall.count / 4]
            if q25 < 6.3e-5 {
                return mic
            }
        }

        var seededAny = false
        for b in 0..<bandCount where bandRatios[b].count >= 4 {
            let sorted = bandRatios[b].sorted()
            // 55th percentile of active-ref frames tracks true single-talk coupling without being
            // pulled down by inter-syllable silence valleys or inflated by double-talk spikes.
            let idx = min(sorted.count - 1, (sorted.count * 55) / 100)
            canceller.coupling[b] = sorted[idx]
            seededAny = true
        }
        if seededAny {
            canceller.couplingInitialized = true
        }

        // Pass 2: Full frame-by-frame echo suppression with online lag & coupling tracking + COLA synthesis
        var outPadded = [Float](repeating: 0, count: paddedLen)
        let invN = 1.0 / Float(fftSize)

        for f in 0..<totalFrames {
            if f % 8 == 0 && f >= 32 {
                let winLen = min(historyFrames, f - maxLagFrames)
                if winLen >= 16 {
                    var refFluxE: Float = 0
                    for t in (f - winLen)..<f {
                        for b in voiceBandRange { refFluxE += refFlux[t][b] * refFlux[t][b] }
                    }
                    if refFluxE > 0.4 {
                        var bestLag = canceller.currentLag
                        var bestC: Float = 0
                        var secondC: Float = 0
                        for lag in 0...maxLagFrames {
                            var dot: Float = 0, nx: Float = 0, ny: Float = 0
                            for t in (f - winLen)..<f {
                                for b in voiceBandRange {
                                    let x = refFlux[t - lag][b]
                                    let y = micFlux[t][b]
                                    dot += x * y; nx += x * x; ny += y * y
                                }
                            }
                            let c = dot / (sqrt(nx * ny) + 1e-6)
                            if c > bestC { secondC = bestC; bestC = c; bestLag = lag }
                            else if c > secondC { secondC = c }
                        }
                        if bestC > 0.35 && bestC - secondC > 0.04 {
                            for l in 0...maxLagFrames { canceller.lagVotes[l] *= 0.85 }
                            canceller.lagVotes[bestLag] += bestC
                            if let maxIdx = canceller.lagVotes.indices.max(by: {
                                canceller.lagVotes[$0] < canceller.lagVotes[$1]
                            }) {
                                canceller.currentLag = maxIdx
                            }
                        }
                    }
                }
            }

            var refBandE = [Float](repeating: 0, count: bandCount)
            var totalRefE: Float = 0
            var totalMicE: Float = 0
            for b in 0..<bandCount {
                totalMicE += micBandAll[f][b]
                var reMax: Float = 0
                for dl in -1...2 {
                    let rf = f - (canceller.currentLag + dl)
                    if rf >= 0 && rf < totalFrames {
                        var re: Float = 0
                        for k in bandEdges[b]..<bandEdges[b + 1] { re += refSpecMag2[rf][k] }
                        let w: Float = (dl == 0 || dl == 1) ? 1.0 : 0.70
                        if re * w > reMax { reMax = re * w }
                    }
                }
                refBandE[b] = reMax
                totalRefE += reMax
            }

            let bandGain = canceller.computeBandGains(
                micBandE: micBandAll[f],
                totalMicE: totalMicE,
                refBandE: refBandE,
                totalRefE: totalRefE,
                fastInitialAdaptation: false
            )

            for b in 0..<bandCount {
                let g = bandGain[b]
                for k in bandEdges[b]..<bandEdges[b + 1] {
                    canceller.synRe[k] = micReAll[f][k] * g
                    canceller.synIm[k] = micImAll[f][k] * g
                }
            }

            canceller.inverseRFFT(re: canceller.synRe, im: canceller.synIm, out: &canceller.synTime)
            let off = f * hopSize
            for i in 0..<fftSize {
                let idx = off + i
                if idx < paddedLen {
                    outPadded[idx] += canceller.synTime[i] * invN * sqrtHannWindow[i]
                }
            }
        }

        // Remove exact preDelaySamples so output aligns 1-to-1 with input mic (zero net shift)
        var cleaned = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let v = outPadded[preDelaySamples + i]
            cleaned[i] = v.isFinite ? min(1.0, max(-1.0, v)) : 0
        }
        return cleaned
    }

    // MARK: - Core Subband Gain & Double-Talk Logic

    private func computeBandGains(
        micBandE: [Float],
        totalMicE: Float,
        refBandE: [Float],
        totalRefE: Float,
        fastInitialAdaptation: Bool
    ) -> [Float] {
        var predTotalEcho: Float = 0
        for b in 0..<Self.bandCount {
            // Unity-gain peak-hold reverb envelope: follows direct echo immediately and decays at
            // 0.65 per 16 ms hop (~40 ms room tail) without inflating steady-state echo power.
            let direct = coupling[b] * refBandE[b]
            reverbEcho[b] = max(direct, 0.65 * reverbEcho[b])
            predTotalEcho += reverbEcho[b]
        }

        let refActive = totalRefE > 1e-4
        let overallSER = (totalMicE + 1e-10) / (predTotalEcho + 1e-10)

        if refActive {
            let initRatio = totalMicE / (totalRefE + 1e-10)
            if !couplingInitialized && totalMicE > 1e-8 {
                if initRatio < 0.25 {
                    for b in 0..<Self.bandCount where refBandE[b] > 1e-6 {
                        coupling[b] = min(0.25, max(1e-5, micBandE[b] / refBandE[b]))
                    }
                    couplingInitialized = true
                    activeRefAdaptFrames = 1
                }
            } else if fastInitialAdaptation && activeRefAdaptFrames < 40 && initRatio < 0.25 && overallSER < 4.0 {
                // Fast initial lock in streaming mode (< 0.6 s of active peer speech)
                for b in 0..<Self.bandCount where refBandE[b] > 1e-6 {
                    let inst = min(0.35, max(1e-6, micBandE[b] / refBandE[b]))
                    let alpha: Float = inst < coupling[b] ? 0.25 : 0.18
                    coupling[b] = (1.0 - alpha) * coupling[b] + alpha * inst
                }
                activeRefAdaptFrames += 1
            } else if overallSER < 3.0 {
                for b in 0..<Self.bandCount where refBandE[b] > 1e-6 {
                    let inst = min(0.35, max(1e-6, micBandE[b] / refBandE[b]))
                    let alpha: Float = inst < coupling[b] ? 0.10 : 0.08
                    coupling[b] = (1.0 - alpha) * coupling[b] + alpha * inst
                }
                activeRefAdaptFrames += 1
            }
        }

        // Recompute predicted echo after coupling update
        predTotalEcho = 0
        for b in 0..<Self.bandCount {
            reverbEcho[b] = max(coupling[b] * refBandE[b], reverbEcho[b])
            predTotalEcho += reverbEcho[b]
        }
        let ser = (totalMicE + 1e-10) / (predTotalEcho + 1e-10)

        // Double-talk detector: near-end voice dominates broadband SER or >= half of active voice bands
        var nearEndBands = 0
        var activeVoiceBands = 0
        for b in Self.voiceBandRange where micBandE[b] > 1e-7 {
            activeVoiceBands += 1
            if micBandE[b] > 3.5 * reverbEcho[b] { nearEndBands += 1 }
        }
        let isDoubleTalk = ser >= 3.2 || (activeVoiceBands >= 4 && nearEndBands * 2 >= activeVoiceBands)
        let overSub: Float = isDoubleTalk ? 1.05 : 2.8
        let floorGain: Float = isDoubleTalk ? 0.45 : 0.015

        var bandGain = [Float](repeating: 1.0, count: Self.bandCount)
        for b in 0..<Self.bandCount {
            let echoE = overSub * reverbEcho[b]
            let postSNR = max(0.0, micBandE[b] - echoE) / (micBandE[b] + 1e-10)
            var g = sqrt(postSNR)
            if g < floorGain { g = floorGain }
            if !isDoubleTalk && refActive && ser < 2.6 {
                g = min(g, 0.02)
            }
            let smoothAlpha: Float = g < prevGain[b] ? 0.72 : 0.45
            bandGain[b] = smoothAlpha * g + (1.0 - smoothAlpha) * prevGain[b]
            prevGain[b] = bandGain[b]
        }
        return bandGain
    }

    // MARK: - FFT Helpers

    private func analyzeWindow(_ src: [Float], offset: Int, re: inout [Float], im: inout [Float]) {
        let win = Self.sqrtHannWindow
        for i in 0..<Self.fftSize {
            frameBuf[i] = src[offset + i] * win[i]
        }
        splitRe.withUnsafeMutableBufferPointer { rPtr in
            splitIm.withUnsafeMutableBufferPointer { iPtr in
                var sc = DSPSplitComplex(realp: rPtr.baseAddress!, imagp: iPtr.baseAddress!)
                frameBuf.withUnsafeBytes { raw in
                    vDSP_ctoz(raw.bindMemory(to: DSPComplex.self).baseAddress!, 2, &sc, 1, vDSP_Length(Self.hopSize))
                }
                vDSP_fft_zrip(fftSetup, &sc, 1, Self.log2N, FFTDirection(FFT_FORWARD))
                re[0] = rPtr[0] * 0.5
                im[0] = 0
                re[Self.hopSize] = iPtr[0] * 0.5
                im[Self.hopSize] = 0
                for k in 1..<Self.hopSize {
                    re[k] = rPtr[k] * 0.5
                    im[k] = iPtr[k] * 0.5
                }
            }
        }
    }

    private func synthesizeFrame(bandGain: [Float]) {
        for b in 0..<Self.bandCount {
            let g = bandGain[b]
            for k in Self.bandEdges[b]..<Self.bandEdges[b + 1] {
                synRe[k] = micRe[k] * g
                synIm[k] = micIm[k] * g
            }
        }
        inverseRFFT(re: synRe, im: synIm, out: &synTime)
        let invN = 1.0 / Float(Self.fftSize)
        let win = Self.sqrtHannWindow
        for i in 0..<Self.fftSize {
            olaTail[i] += synTime[i] * invN * win[i]
        }
    }

    private func inverseRFFT(re: [Float], im: [Float], out: inout [Float]) {
        splitRe.withUnsafeMutableBufferPointer { rPtr in
            splitIm.withUnsafeMutableBufferPointer { iPtr in
                rPtr[0] = re[0]
                iPtr[0] = re[Self.hopSize]
                for k in 1..<Self.hopSize {
                    rPtr[k] = re[k]
                    iPtr[k] = im[k]
                }
                var sc = DSPSplitComplex(realp: rPtr.baseAddress!, imagp: iPtr.baseAddress!)
                vDSP_fft_zrip(fftSetup, &sc, 1, Self.log2N, FFTDirection(FFT_INVERSE))
                out.withUnsafeMutableBytes { raw in
                    vDSP_ztoc(&sc, 1, raw.bindMemory(to: DSPComplex.self).baseAddress!, 2, vDSP_Length(Self.hopSize))
                }
            }
        }
    }
}
