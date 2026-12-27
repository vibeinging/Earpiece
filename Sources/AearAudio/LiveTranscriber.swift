import Accelerate
import AVFoundation
import AearCore
import CoreMedia
import Foundation
import Speech
@preconcurrency import AVFAudio

/// One live-transcribed utterance from the chunk currently being recorded.
/// Replaced seamlessly by the offline chunk transcript once the chunk seals.
public struct LiveUtterance: Equatable, Sendable, Identifiable {
    public enum SpeakerTrack: String, Codable, Equatable, Sendable { case mixed, me, peer }

    public let id: UUID
    /// Wall-clock instant of the utterance's first sound.
    public var startMS: Int64
    public var text: String
    public var isFinal: Bool
    public var track: SpeakerTrack = .mixed
    public var translatedText: String? = nil
    public var localeIdentifier: String? = nil

    public init(
        id: UUID = UUID(), startMS: Int64, text: String, isFinal: Bool,
        track: SpeakerTrack = .mixed, translatedText: String? = nil, localeIdentifier: String? = nil
    ) {
        self.id = id
        self.startMS = startMS
        self.text = text
        self.isFinal = isFinal
        self.track = track
        self.translatedText = translatedText
        self.localeIdentifier = localeIdentifier
    }
}

/// Streams live 16 kHz mono Float32 PCM buffers into the selected recognizer so the UI shows
/// spoken words within 1–2 seconds instead of waiting for a 5-minute chunk to seal.
///
/// Designed to never stall recording: `feed(_:)` drops buffers if the session is still starting
/// or the bounded stream is full, and all analyzer work happens on its own task.
public final class LiveTranscriber: @unchecked Sendable {
    public let track: LiveUtterance.SpeakerTrack
    private var currentLocale: Locale
    private var backend: LocalASRBackend = .autoSenseVoice
    private var corrector = GlossaryCorrector()

    var currentCorrector: GlossaryCorrector { lock.withLock { corrector } }

    func usesSenseVoice(modelDownloaded: @autoclosure () -> Bool) -> Bool {
        lock.withLock { backend } == .autoSenseVoice && modelDownloaded()
    }

    public func updateASRBackend(_ backend: LocalASRBackend) {
        replaceSession(anchorMS: DayTime.nowMS(), newBackend: backend)
    }

    public func updateGlossaryCorrector(_ corrector: GlossaryCorrector) {
        lock.withLock { self.corrector = corrector }
    }

    public var locale: Locale { lock.withLock { currentLocale } }
    /// Called on an arbitrary thread whenever finalized lines or the in-progress draft change.
    public var onUpdate: (@Sendable (_ finalized: [LiveUtterance], _ volatile: LiveUtterance?) -> Void)?

    private struct TimedPCM: Sendable {
        let buffer: AVAudioPCMBuffer
        let wallStartMS: Int64
    }

    private let lock = NSLock()
    private var pcmContinuation: AsyncStream<TimedPCM>.Continuation?
    private var converter: AVAudioConverter?
    private var targetFormat: AVAudioFormat?
    private var analyzerTimeline: LiveStreamTimeline?
    private var sessionTask: Task<Void, Never>?
    private var sessionID = UUID()
    private var finalized: [LiveUtterance] = []
    private var volatile: LiveUtterance?
    private var running = false
    private var lastSpeechHostTime: UInt64 = 0

    private static let speechRMSThreshold: Float = 0.004
    private static let machSecondsPerTick: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        guard info.denom > 0 else { return 1e-9 }
        return Double(info.numer) / Double(info.denom) / 1_000_000_000
    }()
    private static let hangoverTicks: UInt64 = UInt64(2.0 / machSecondsPerTick)

    public init(locale: Locale = Locale(identifier: "zh-CN"), track: LiveUtterance.SpeakerTrack = .mixed) {
        self.currentLocale = locale
        self.track = track
    }

    public var isActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    /// Starts (or restarts) a streaming session anchored at `startMS` (wall-clock ms).
    public func start(anchorMS: Int64 = DayTime.nowMS()) {
        replaceSession(anchorMS: anchorMS)
    }

    public func updateLocale(_ newLocale: Locale) {
        replaceSession(anchorMS: DayTime.nowMS(), newLocale: newLocale)
    }

    /// Feeds one converted 16 kHz mono Float32 PCM buffer from `AudioRecorder`'s writer queue.
    /// Drops sustained silence (>2s below -48 dBFS RMS) before crossing IPC to `localspeechrecognition`.
    public func feed(_ buffer: AVAudioPCMBuffer) {
        let count = Int(buffer.frameLength)
        guard count > 0, let channel = buffer.floatChannelData?[0] else { return }
        // The writer receives a completed buffer. Timestamp its first sample before
        // conversion and queueing so recognition latency cannot shift the transcript.
        let durationMS = Double(count) * 1000 / buffer.format.sampleRate
        let wallStartMS = DayTime.nowMS() - Int64(durationMS.rounded())
        var rms: Float = 0
        vDSP_rmsqv(channel, 1, &rms, vDSP_Length(count))
        let now = mach_absolute_time()

        lock.lock()
        guard running, let pcmContinuation, let targetFormat else {
            lock.unlock()
            return
        }
        if rms >= Self.speechRMSThreshold {
            lastSpeechHostTime = now
        } else if lastSpeechHostTime == 0 || (now &- lastSpeechHostTime) > Self.hangoverTicks {
            lock.unlock()
            return
        }
        let converter = self.converter
        lock.unlock()

        guard let out = Self.makeInputBuffer(from: buffer, target: targetFormat, converter: converter) else { return }
        pcmContinuation.yield(TimedPCM(buffer: out, wallStartMS: wallStartMS))
    }

    /// Stops live transcription and clears any in-progress draft.
    public func stop() {
        replaceSession(anchorMS: nil)
    }

    /// Drops finalized live lines older than `cutoffMS` (called once the sealed chunk's offline
    /// transcript has been stored, so there is no gap or duplicate).
    public func discardFinalized(before cutoffMS: Int64) {
        lock.lock()
        finalized.removeAll { $0.startMS < cutoffMS }
        let snapFinal = finalized
        let snapVolatile = volatile
        let handler = onUpdate
        lock.unlock()
        handler?(snapFinal, snapVolatile)
    }

    // MARK: - Internals

    /// Invalidate the old stream and publish its replacement under one lock. A language
    /// change preserves finalized lines and never starts an idle transcriber.
    private func replaceSession(anchorMS: Int64?, newLocale: Locale? = nil, newBackend: LocalASRBackend? = nil) {
        lock.lock()
        if let newBackend {
            guard backend != newBackend else { lock.unlock(); return }
            backend = newBackend
            guard running else { lock.unlock(); return }
        }
        if let newLocale {
            guard newLocale != currentLocale else {
                lock.unlock()
                return
            }
            currentLocale = newLocale
            guard running else {
                lock.unlock()
                return
            }
        }
        let oldContinuation = pcmContinuation
        let oldTask = sessionTask
        let id = UUID()
        sessionID = id
        running = anchorMS != nil
        analyzerTimeline = nil
        pcmContinuation = nil
        converter = nil
        targetFormat = nil
        volatile = nil
        lastSpeechHostTime = 0
        if let anchorMS {
            let locale = currentLocale
            sessionTask = Task<Void, Never>(priority: .utility) { [weak self] in
                await self?.runSession(id: id, anchorMS: anchorMS, locale: locale)
            }
        } else {
            sessionTask = nil
            finalized.removeAll()
        }
        let handler = onUpdate
        let snapshot = finalized
        lock.unlock()

        oldContinuation?.finish()
        oldTask?.cancel()
        if anchorMS == nil || newLocale != nil || newBackend != nil { handler?(snapshot, nil) }
    }

    private func runSession(id: UUID, anchorMS: Int64, locale: Locale) async {
        if usesSenseVoice(modelDownloaded: SenseVoiceService.modelIsDownloaded) {
            do {
                try await runSenseVoiceSession(id: id, anchorMS: anchorMS)
                return
            } catch {
                guard !Task.isCancelled else { return }
                clearVolatile(sessionID: id)
            }
        }
        if #available(macOS 26.0, *), SpeechTranscriber.isAvailable {
            if await runModernSession(id: id, anchorMS: anchorMS, locale: locale) {
                return
            }
        }
        await runSFSpeechSession(id: id, anchorMS: anchorMS, locale: locale)
    }

    /// Runs streaming live captions with macOS 26 `SpeechAnalyzer` (Apple Silicon).
    /// Returns `false` if `SpeechTranscriber` is not installed for `locale` so caller can fall back.
    /// Count samples, not callback intervals. Input packets can straddle a sentence boundary.
    struct SenseVoiceBuffer {
        struct Window {
            let samples: [Float]
            let startMS: Int64
            let isFinal: Bool
        }

        private static let samplesPerMS = 16
        private static let finalSilence = 450 * samplesPerMS
        private static let maximumLength = 20_000 * samplesPerMS
        private static let draftInterval = 750 * samplesPerMS
        private var samples: [Float] = []
        private var utteranceWallStartMS: Int64 = 0
        private var trailingSilence = 0
        private var newSpeech = 0

        mutating func append(_ packet: UnsafeBufferPointer<Float>, wallStartMS: Int64) -> [Window] {
            guard let base = packet.baseAddress else { return [] }
            var windows: [Window] = []
            var offset = 0
            while offset < packet.count {
                // Measure at most 10 ms at a time, including for large capture packets.
                var count = min(160, packet.count - offset, Self.maximumLength - samples.count)
                var rms: Float = 0
                vDSP_rmsqv(base + offset, 1, &rms, vDSP_Length(count))
                let voiced = rms >= LiveTranscriber.speechRMSThreshold
                if samples.isEmpty {
                    guard voiced else { offset += count; continue }
                    utteranceWallStartMS = wallStartMS + Int64(offset / Self.samplesPerMS)
                }
                if voiced {
                    trailingSilence = 0
                    newSpeech += count
                } else {
                    count = min(count, Self.finalSilence - trailingSilence)
                    trailingSilence += count
                }
                samples.append(contentsOf: UnsafeBufferPointer(start: base + offset, count: count))
                offset += count
                let final = trailingSilence >= Self.finalSilence || samples.count >= Self.maximumLength
                if final || newSpeech >= Self.draftInterval {
                    windows.append(Window(samples: samples, startMS: utteranceWallStartMS, isFinal: final))
                    newSpeech = 0
                    if final {
                        samples = []
                        trailingSilence = 0
                    }
                }
            }
            return windows
        }
    }

    private func runSenseVoiceSession(id: UUID, anchorMS: Int64) async throws {
        let (stream, continuation) = AsyncStream.makeStream(of: TimedPCM.self, bufferingPolicy: .bufferingNewest(512))
        defer { continuation.finish() }
        guard installStream(id: id, format: AudioSettings.pcmFormat, converter: nil, continuation: continuation)
        else { return }

        var buffer = SenseVoiceBuffer()
        for await packet in stream {
            try Task.checkCancellation()
            guard let channel = packet.buffer.floatChannelData?[0] else { continue }
            let pcm = UnsafeBufferPointer(start: channel, count: Int(packet.buffer.frameLength))
            let windows = withExtendedLifetime(packet.buffer) {
                buffer.append(pcm, wallStartMS: packet.wallStartMS)
            }
            for window in windows {
                try Task.checkCancellation()
                let result = try await SenseVoiceService.shared.transcribeSamples(window.samples, corrector: currentCorrector)
                try Task.checkCancellation()
                guard !result.isNonSpeech, !TranscriptText.spokenText(result.text).isEmpty else {
                    clearVolatile(sessionID: id)
                    continue
                }
                publishText(result.text, startMS: window.startMS, isFinal: window.isFinal, sessionID: id,
                            localeIdentifier: result.detectedLanguage == "en" ? "en-US" : "zh-CN")
            }
        }
    }

    @available(macOS 26.0, *)
    private func runModernSession(id: UUID, anchorMS: Int64, locale: Locale) async -> Bool {
        guard await SpeechTranscriber.supportedLocale(equivalentTo: locale) != nil else { return false }
        let transcriber = SpeechTranscriber(
            locale: locale,
            transcriptionOptions: [],
            reportingOptions: [.volatileResults, .fastResults],
            attributeOptions: [.audioTimeRange, .transcriptionConfidence]
        )
        guard await AssetInventory.status(forModules: [transcriber]) == .installed else { return false }

        let chosenFormat = await SpeechAnalyzer.bestAvailableAudioFormat(
            compatibleWith: [transcriber],
            considering: AudioSettings.pcmFormat
        ) ?? AudioSettings.pcmFormat

        let conv: AVAudioConverter?
        if chosenFormat == AudioSettings.pcmFormat {
            conv = nil
        } else {
            conv = AVAudioConverter(from: AudioSettings.pcmFormat, to: chosenFormat)
        }

        let analyzer = SpeechAnalyzer(
            modules: [transcriber],
            options: SpeechAnalyzer.Options(priority: .utility, modelRetention: .whileInUse)
        )
        do {
            try await analyzer.prepareToAnalyze(in: chosenFormat)
        } catch {
            return true
        }

        let (pcmStream, pcmCont) = AsyncStream.makeStream(of: TimedPCM.self, bufferingPolicy: .bufferingNewest(64))
        guard installStream(id: id, format: chosenFormat, converter: conv, continuation: pcmCont) else {
            pcmCont.finish()
            return true
        }

        // Do not evict an input already counted on the analyzer's clock.
        let (inputStream, inputCont) = AsyncStream.makeStream(of: AnalyzerInput.self, bufferingPolicy: .bufferingOldest(64))
        let bridge = Task<Void, Never>(priority: .utility) {
            for await packet in pcmStream {
                guard !Task.isCancelled else { break }
                self.lock.withLock {
                    guard self.sessionID == id, self.running else { return }
                    if case .enqueued = inputCont.yield(AnalyzerInput(buffer: packet.buffer)) {
                        self.analyzerTimeline?.recordSubmission(
                            frameCount: Int(packet.buffer.frameLength), wallStartMS: packet.wallStartMS
                        )
                    }
                }
            }
            inputCont.finish()
        }
        defer {
            bridge.cancel()
            inputCont.finish()
        }

        do {
            try await analyzer.start(inputSequence: inputStream)
            await withTaskCancellationHandler {
                do {
                    for try await result in transcriber.results {
                        guard !Task.isCancelled else { break }
                        self.handle(result: result, sessionID: id, anchorMS: anchorMS)
                    }
                } catch {
                    // Stream cancelled or ended.
                }
            } onCancel: {
                Task {
                    await analyzer.cancelAndFinishNow()
                }
            }
            await analyzer.cancelAndFinishNow()
        } catch {
            await analyzer.cancelAndFinishNow()
        }
        return true
    }

    private final class SFSpeechLiveState: @unchecked Sendable {
        private let lock = NSLock()
        private var token = UUID()
        private var timeline = LiveStreamTimeline(sampleRate: AudioSettings.pcmFormat.sampleRate)

        func record(_ packet: TimedPCM, for activeRequest: SFSpeechAudioBufferRecognitionRequest) -> Bool {
            lock.withLock {
                guard request === activeRequest, !suspendedByBatch else { return false }
                timeline.recordSubmission(frameCount: Int(packet.buffer.frameLength), wallStartMS: packet.wallStartMS)
                return true
            }
        }

        func wallTime(_ seconds: Double, token candidate: UUID) -> Int64? {
            lock.withLock {
                guard token == candidate else { return nil }
                return timeline.mapStreamOffsetToWallMS(seconds)
            }
        }

        private var request: SFSpeechAudioBufferRecognitionRequest?
        private var task: SFSpeechRecognitionTask?
        private var startedAt: Date?
        private var needsRotate = true
        private var preferOnDevice: Bool
        private var suspendedByBatch = false

        init(preferOnDevice: Bool) {
            self.preferOnDevice = preferOnDevice
        }

        func isSuspended() -> Bool {
            lock.withLock { suspendedByBatch }
        }

        func setSuspended(_ suspended: Bool) {
            let toTearDown: (SFSpeechAudioBufferRecognitionRequest?, SFSpeechRecognitionTask?) = lock.withLock {
                suspendedByBatch = suspended
                if suspended {
                    let r = request
                    let k = task
                    request = nil
                    task = nil
                    startedAt = nil
                    token = UUID()
                    needsRotate = true
                    return (r, k)
                } else {
                    needsRotate = true
                    return (nil, nil)
                }
            }
            toTearDown.0?.endAudio()
            toTearDown.1?.cancel()
        }

        func tearDown() {
            let (req, t) = lock.withLock { () -> (SFSpeechAudioBufferRecognitionRequest?, SFSpeechRecognitionTask?) in
                let r = request
                let k = task
                request = nil
                task = nil
                startedAt = nil
                token = UUID()
                return (r, k)
            }
            req?.endAudio()
            t?.cancel()
        }

        func currentRequestIfValid() -> SFSpeechAudioBufferRecognitionRequest? {
            lock.withLock {
                guard !needsRotate,
                      let req = request,
                      let started = startedAt,
                      Date().timeIntervalSince(started) < 50 else {
                    return nil
                }
                return req
            }
        }

        func shouldPreferOnDevice() -> Bool {
            lock.withLock { preferOnDevice }
        }

        func install(token: UUID, request: SFSpeechAudioBufferRecognitionRequest, task: SFSpeechRecognitionTask) {
            lock.withLock {
                timeline = LiveStreamTimeline(sampleRate: AudioSettings.pcmFormat.sampleRate)
                self.token = token
                self.request = request
                self.task = task
                self.startedAt = Date()
                self.needsRotate = false
            }
        }

        func isCurrent(_ candidate: UUID) -> Bool {
            lock.withLock { token == candidate }
        }

        func markRotate(ifCurrent candidate: UUID, disableOnDevice: Bool = false) {
            lock.withLock {
                guard token == candidate else { return }
                if disableOnDevice { preferOnDevice = false }
                needsRotate = true
            }
        }
    }

    /// Streaming live captions fallback using `SFSpeechRecognizer` for Intel Macs and macOS 14–15.
    private func runSFSpeechSession(id: UUID, anchorMS: Int64, locale: Locale) async {
        guard SFSpeechRecognizer.authorizationStatus() == .authorized,
              let recognizer = SpeechEngine.makeSFSpeechRecognizer(for: locale) else { return }

        let (pcmStream, pcmCont) = AsyncStream.makeStream(of: TimedPCM.self, bufferingPolicy: .bufferingNewest(64))
        guard installStream(id: id, format: AudioSettings.pcmFormat, converter: nil, continuation: pcmCont) else {
            pcmCont.finish()
            return
        }

        let state = SFSpeechLiveState(preferOnDevice: recognizer.supportsOnDeviceRecognition)
        let initiallySuspended = await SFSpeechRecognitionGate.shared.registerLiveSession(id: id) { suspended in
            state.setSuspended(suspended)
        }
        if initiallySuspended {
            state.setSuspended(true)
        }
        defer {
            state.tearDown()
            Task { await SFSpeechRecognitionGate.shared.unregisterLiveSession(id: id) }
        }

        let startFreshSubRequest: () -> SFSpeechAudioBufferRecognitionRequest = { [weak self] in
            state.tearDown()
            self?.commitCurrentVolatile(sessionID: id)

            let token = UUID()
            let subAnchorMS = DayTime.nowMS()
            let request = SFSpeechAudioBufferRecognitionRequest()
            request.shouldReportPartialResults = true
            request.addsPunctuation = true
            let useOnDevice = state.shouldPreferOnDevice()
            request.requiresOnDeviceRecognition = useOnDevice

            let task = recognizer.recognitionTask(with: request) { [weak self] result, error in
                guard let self, state.isCurrent(token) else { return }
                if let result {
                    let raw = result.bestTranscription.formattedString
                    let offsetSec = result.bestTranscription.segments.first?.timestamp ?? 0
                    let startMS = state.wallTime(offsetSec, token: token) ?? subAnchorMS
                    self.publishText(self.currentCorrector.correct(raw), startMS: startMS, isFinal: result.isFinal, sessionID: id)
                    if result.isFinal {
                        state.markRotate(ifCurrent: token)
                    }
                }
                if let error {
                    let ns = error as NSError
                    let isNoSpeech = (ns.domain == "kAFAssistantErrorDomain" && ns.code == 1110)
                    state.markRotate(ifCurrent: token, disableOnDevice: useOnDevice && !isNoSpeech)
                }
            }
            state.install(token: token, request: request, task: task)
            return request
        }

        await withTaskCancellationHandler {
            for await packet in pcmStream {
                guard !Task.isCancelled else { break }
                if state.isSuspended() { continue }
                let requestToUse = state.currentRequestIfValid() ?? startFreshSubRequest()
                if state.record(packet, for: requestToUse) {
                    requestToUse.append(packet.buffer)
                }
            }
        } onCancel: {
            state.tearDown()
        }
    }

    private func publishText(
        _ raw: String, startMS: Int64, isFinal: Bool, sessionID id: UUID, localeIdentifier: String? = nil
    ) {
        let text = TranscriptText.normalize(raw)
        let spoken = TranscriptText.spokenText(text)
        if spoken.isEmpty {
            if isFinal { clearVolatile(sessionID: id) }
            return
        }
        lock.lock()
        guard running, self.sessionID == id else {
            lock.unlock()
            return
        }
        if isFinal {
            finalized.append(LiveUtterance(startMS: startMS, text: text, isFinal: true, track: track, localeIdentifier: localeIdentifier ?? currentLocale.identifier))
            if finalized.count > 30 { finalized.removeFirst(finalized.count - 30) }
            volatile = nil
        } else {
            volatile = LiveUtterance(startMS: startMS, text: text, isFinal: false, track: track, localeIdentifier: localeIdentifier ?? currentLocale.identifier)
        }
        let snapFinal = finalized
        let snapVolatile = volatile
        let handler = onUpdate
        lock.unlock()
        handler?(snapFinal, snapVolatile)
    }

    private func commitCurrentVolatile(sessionID id: UUID) {
        lock.lock()
        guard running, self.sessionID == id, let draft = volatile else {
            lock.unlock()
            return
        }
        if !TranscriptText.spokenText(draft.text).isEmpty {
            var line = draft
            line.isFinal = true
            finalized.append(line)
            if finalized.count > 30 { finalized.removeFirst(finalized.count - 30) }
        }
        volatile = nil
        let snapFinal = finalized
        let handler = onUpdate
        lock.unlock()
        handler?(snapFinal, nil)
    }

    private func installStream(
        id: UUID, format: AVAudioFormat, converter: AVAudioConverter?,
        continuation: AsyncStream<TimedPCM>.Continuation
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard running, sessionID == id else { return false }
        analyzerTimeline = LiveStreamTimeline(sampleRate: format.sampleRate)
        targetFormat = format
        self.converter = converter
        self.pcmContinuation = continuation
        return true
    }

    @available(macOS 26.0, *)
    private func handle(result: SpeechTranscriber.Result, sessionID id: UUID, anchorMS: Int64) {
        let raw = currentCorrector.correct(String(result.text.characters))
        let text = TranscriptText.normalize(raw)
        let spoken = TranscriptText.spokenText(text)

        let offsetSec = CMTimeGetSeconds(result.range.start)

        // Filter obvious low-confidence 1–2 char fillers on finalized results.
        if result.isFinal {
            guard !spoken.isEmpty else {
                clearVolatile(sessionID: id)
                return
            }
            let confs = result.text.runs.compactMap { run -> Double? in
                let piece = String(result.text[run.range].characters)
                guard !TranscriptText.spokenText(piece).isEmpty else { return nil }
                return run.transcriptionConfidence
            }
            if !confs.isEmpty {
                let mean = confs.reduce(0, +) / Double(confs.count)
                if mean < SpeechGate.standard.minimumConfidence { clearVolatile(sessionID: id); return }
                if spoken.count <= SpeechGate.standard.fillerLength, mean < SpeechGate.standard.minimumFillerConfidence {
                    clearVolatile(sessionID: id)
                    return
                }
            }
        } else if spoken.isEmpty {
            return
        }

        lock.lock()
        guard running, self.sessionID == id else {
            lock.unlock()
            return
        }
        let startMS = analyzerTimeline?.mapStreamOffsetToWallMS(offsetSec) ?? anchorMS
        if result.isFinal {
            finalized.append(LiveUtterance(startMS: startMS, text: text, isFinal: true, track: track, localeIdentifier: currentLocale.identifier))
            if finalized.count > 30 { finalized.removeFirst(finalized.count - 30) }
            volatile = nil
        } else {
            volatile = LiveUtterance(startMS: startMS, text: text, isFinal: false, track: track, localeIdentifier: currentLocale.identifier)
        }
        let snapFinal = finalized
        let snapVolatile = volatile
        let handler = onUpdate
        lock.unlock()
        handler?(snapFinal, snapVolatile)
    }

    private func clearVolatile(sessionID id: UUID) {
        lock.lock()
        guard running, self.sessionID == id, volatile != nil else {
            lock.unlock()
            return
        }
        volatile = nil
        let snapFinal = finalized
        let handler = onUpdate
        lock.unlock()
        handler?(snapFinal, nil)
    }

    private static func makeInputBuffer(
        from source: AVAudioPCMBuffer, target: AVAudioFormat, converter: AVAudioConverter?
    ) -> AVAudioPCMBuffer? {
        if let converter {
            let ratio = target.sampleRate / source.format.sampleRate
            let capacity = AVAudioFrameCount((Double(source.frameLength) * ratio).rounded(.up)) + 32
            guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: max(capacity, 1)) else { return nil }
            var consumed = false
            var error: NSError?
            let status = converter.convert(to: out, error: &error) { _, outStatus in
                if consumed { outStatus.pointee = .noDataNow; return nil }
                consumed = true
                outStatus.pointee = .haveData
                return source
            }
            guard status != .error, out.frameLength > 0 else { return nil }
            return out
        }
        // Same format: copy into a dedicated buffer so the analyzer owns its memory.
        guard let copy = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: source.frameLength),
              let src = source.floatChannelData?[0], let dst = copy.floatChannelData?[0] else { return nil }
        dst.update(from: src, count: Int(source.frameLength))
        copy.frameLength = source.frameLength
        return copy
    }
}
