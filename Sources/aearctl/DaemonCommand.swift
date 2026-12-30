import AearAudio
import AearCore
import AppKit
import AVFoundation
import Foundation

private struct Request: Decodable {
    let id: String
    let cmd: String?
}

private struct CommandError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

@MainActor
func runDaemon(dataDirectory: String?) async -> Int32 {
    let defaultRoot = StorageLayout.applicationSupportDirectory.standardizedFileURL.path
    let usingDefaultDataDir = dataDirectory.map {
        URL(fileURLWithPath: $0, isDirectory: true).standardizedFileURL.path == defaultRoot
    } ?? true
    if let dataDirectory {
        StorageLayout.useRoot(URL(fileURLWithPath: dataDirectory, isDirectory: true))
    } else {
        StorageLayout.migrateLegacyDataDirectoryIfNeeded()
    }
    do {
        let daemon = try Daemon(store: Store(), usingDefaultDataDir: usingDefaultDataDir)
        daemon.bootFromSettings()
        defer { daemon.stop() }
        // Keep meeting callbacks running even while the host is idle.
        while let line = await Task.detached(operation: { readLine() }).value {
            let (reply, shutdown) = await daemon.dispatch(line)
            var bytes = try JSONSerialization.data(withJSONObject: reply)
            bytes.append(0x0a)
            try FileHandle.standardOutput.write(contentsOf: bytes)
            if shutdown { break }
        }
        return 0
    } catch {
        note("耳返 daemon：\(error.localizedDescription)")
        return 1
    }
}

@MainActor
private final class Daemon {
    private let store: Store
    private let settings: AppSettings
    private let recorder: AudioRecorder
    private let tap: SystemAudioTap
    private let mic = LevelTap()
    private let system = LevelTap()
    private var detector: MeetingDetector?
    private var meeting: ActiveMeeting?
    private var lastCallEndedAtMS: Int64?
    private var mode: RecordingMode
    private var usingSilentSource = false

    private let usingDefaultDataDir: Bool
    private var appMonitor: Task<Void, Never>?
    private let transcriptionQueue: TranscriptionQueue
    private let micLive: LiveTranscriber
    private let peerLive: LiveTranscriber
    private var lines: [LiveUtterance.SpeakerTrack: [LiveUtterance]] = [:]
    private var livePreparation: Task<Void, Never>?
    private var snapshotTask: Task<Void, Never>?
    private var modelDownloading = false
    private var modelProgress: Double?
    private var modelFailed = false

    init(store: Store, usingDefaultDataDir: Bool) {
        self.usingDefaultDataDir = usingDefaultDataDir
        self.store = store
        settings = SettingsStore(store: store).load()
        mode = settings.recordingMode
        recorder = AudioRecorder(options: .init(
            outputDirectory: StorageLayout.defaultRecordingsDirectory,
            chunkSeconds: Double(settings.chunkSeconds)
        ))
        tap = SystemAudioTap(mixer: recorder.systemAudioMixer)
        let locale = Locale(identifier: "zh-CN")
        let peerLocale = Locale(identifier: settings.peerLanguageMode.preferredASRIdentifier)
        // Pin the offline engine so a failed inference cannot fall back to Apple Speech.
        let speechEngine = SpeechEngine(locale: locale, kind: .senseVoice)
        speechEngine.setASRBackend(.autoSenseVoice)
        speechEngine.setPeerLocale(settings.peerLanguageMode == .english ? peerLocale : nil)
        transcriptionQueue = TranscriptionQueue(store: store, transcriber: speechEngine)
        micLive = LiveTranscriber(locale: locale, track: .me)
        peerLive = LiveTranscriber(locale: peerLocale, track: .peer)
        for live in [micLive, peerLive] {
            live.updateASRBackend(.autoSenseVoice)
            live.onUpdate = { [weak self, track = live.track] finalized, partial in
                Task { @MainActor [weak self] in
                    guard let self, self.micLive.isActive else { return }
                    self.lines[track] = finalized + (partial.map { [$0] } ?? [])
                    self.scheduleSnapshot()
                }
            }
        }
        recorder.onDualLivePCM = { [weak recorder, micLive, peerLive] mic, system, systemActive in
            guard micLive.isActive else { return }
            if recorder?.isMicrophoneMuted == false { micLive.feed(mic) }
            if systemActive, let system { peerLive.feed(system) }
        }
        recorder.onLevel = { [mic] db in mic.update(db) }
        recorder.onSystemLevel = { [system] peak, _ in system.update(peak) }
        recorder.onEvent = { [transcriptionQueue] event in
            switch event {
            case .chunkSealed(let chunk):
                var record = ChunkRecord(
                    startMS: chunk.startMS, durationMS: chunk.durationMS, day: chunk.day,
                    filePath: chunk.fileURL.path, byteCount: chunk.byteCount,
                    deviceName: chunk.deviceName, droppedFrames: chunk.droppedFrames
                )
                do {
                    try store.insertChunk(&record)
                    if SenseVoiceService.modelIsDownloaded {
                        Task { await transcriptionQueue.run() }
                    }
                } catch { note("录音入库失败：\(error.localizedDescription)") }
            case .error(let message): note(message)
            default: break
            }
        }
    }

    private func isExternalDesktopAppRunning() -> Bool {
        ProcessInfo.processInfo.environment["EARPIECE_ASSUME_EXTERNAL_APP"] == "1" ||
            (usingDefaultDataDir && NSRunningApplication.runningApplications(
                withBundleIdentifier: "com.four.earpiece"
            ).contains { !$0.isTerminated })
    }

    func bootFromSettings() {
        guard !isExternalDesktopAppRunning() else { return }
        if SenseVoiceService.modelIsDownloaded {
            Task { await transcriptionQueue.run() }
        }
        guard settings.startRecordingAtLaunch else { return }
        if mode == .continuous {
            let schedule = settings.recordingSchedule
            guard !schedule.enabled || schedule.isActive(at: Date()),
                  microphonePermission() == "granted" || recorder.isMicrophoneMuted else { return }
        }
        do { try startListening() }
        catch { note("自动启动录音失败：\(error.localizedDescription)") }
    }

    private func startListening() throws {
        guard detector == nil, !isExternalDesktopAppRunning() else { return }
        let detector = MeetingDetector()
        self.detector = detector
        detector.start { [weak self, weak detector] meeting in
            Task { @MainActor [weak self, weak detector] in
                guard let self, let detector, self.detector === detector else { return }
                let hadMeeting = self.meeting != nil
                let previousApp = self.meeting?.app
                self.meeting = meeting
                if let meeting, previousApp != meeting.app {
                    try? self.store.addEvent(.recovered, "检测到「\(meeting.app.displayName)」通话")
                } else if hadMeeting, meeting == nil {
                    self.lastCallEndedAtMS = DayTime.nowMS()
                    if self.mode == .continuous, self.recorder.isRecording {
                        self.stopCapture()
                    }
                }
                do { try self.reconcile() }
                catch { note(error.localizedDescription) }
            }
        }
        if usingDefaultDataDir {
            // A continuous recording may have no meeting changes or host requests.
            appMonitor = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    guard let self else { return }
                    if self.isExternalDesktopAppRunning() { self.stop(); return }
                }
            }
        }
        try reconcile()
    }

    private var modelStatus: String {
        if modelDownloading { return "downloading" }
        if modelFailed { return "error" }
        return SenseVoiceService.modelIsDownloaded ? "ready" : "missing"
    }

    private func installModel() {
        guard !modelDownloading, modelFailed || !SenseVoiceService.modelIsDownloaded else { return }
        modelDownloading = true
        modelFailed = false
        modelProgress = 0
        Task {
            defer {
                modelDownloading = false
                modelProgress = nil
            }
            do {
                try await SenseVoiceService.shared.prepare { [weak self] progress in
                    Task { @MainActor [weak self] in
                        guard let self, self.modelDownloading else { return }
                        self.modelProgress = progress
                    }
                }
                guard !isExternalDesktopAppRunning() else { return }
                startLiveIfReady()
                Task { await transcriptionQueue.run() }
            } catch {
                modelFailed = true
                note("SenseVoice 安装失败：\(error.localizedDescription)")
            }
        }
    }

    private func startLiveIfReady() {
        guard recorder.isRecording, !micLive.isActive, livePreparation == nil,
              !modelFailed, SenseVoiceService.modelIsDownloaded else { return }
        // Check that the cache actually loads before handing audio to LiveTranscriber.
        livePreparation = Task {
            defer { if !Task.isCancelled { livePreparation = nil } }
            do {
                try await SenseVoiceService.shared.prepare()
                guard !Task.isCancelled, recorder.isRecording, !isExternalDesktopAppRunning(),
                      SenseVoiceService.modelIsDownloaded else { return }
                let anchor = DayTime.nowMS()
                micLive.start(anchorMS: anchor)
                peerLive.start(anchorMS: anchor)
                scheduleSnapshot()
            } catch {
                guard !Task.isCancelled else { return }
                modelFailed = true
                note("SenseVoice 加载失败：\(error.localizedDescription)")
            }
        }
    }

    private func scheduleSnapshot() {
        guard snapshotTask == nil else { return }
        snapshotTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
            guard let self else { return }
            self.snapshotTask = nil
            guard self.recorder.isRecording, !self.isExternalDesktopAppRunning() else { return }
            let utterances = self.lines.values.flatMap { $0 }.sorted { $0.startMS < $1.startMS }
            let snapshot: [String: Any] = [
                "updatedAtMS": DayTime.nowMS(), "day": DayTime.dayKey(for: Date()),
                "isRecording": true, "activeMeetingName": self.meeting?.app.displayName as Any,
                "utterances": utterances.map { item -> [String: Any] in
                    ["startMS": item.startMS, "endMS": item.endMS, "text": item.text,
                     "isFinal": item.isFinal, "track": item.track.rawValue]
                }
            ]
            do {
                try JSONSerialization.data(withJSONObject: snapshot)
                    .write(to: StorageLayout.liveTranscriptURL, options: .atomic)
            } catch { note("实时转写写入失败：\(error.localizedDescription)") }
        }
    }

    func dispatch(_ line: String) async -> ([String: Any], Bool) {
        let data = Data(line.utf8)
        var id: Any = NSNull()
        do {
            let request = try JSONDecoder().decode(Request.self, from: data)
            id = request.id
            guard let cmd = request.cmd else { throw CommandError("缺少 cmd") }
            let payload = try await execute(cmd, id: request.id, data: data)
            return (["id": id, "ok": true, "data": payload], cmd == "shutdown")
        } catch {
            return (["id": id, "ok": false, "error": error.localizedDescription], false)
        }
    }

    private func execute(_ cmd: String, id requestID: String, data: Data) async throws -> Any {
        let decoder = JSONDecoder()
        switch cmd {
        case "status": break
        case "start":
            try startListening()
        case "authorize":
            struct Authorization: Decodable {
                let includeSystemAudio: Bool?
                let openSettings: Bool?
            }
            let input = try decoder.decode(Authorization.self, from: data)
            if input.openSettings == true, AVAudioApplication.shared.recordPermission == .denied {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
            } else {
                _ = await AVAudioApplication.requestRecordPermission()
                if input.includeSystemAudio == true {
                    _ = try? await SystemAudioTap.probePermissionAndSignal(durationSeconds: 0.25)
                }
            }
        case "install_model": installModel()
        case "summary_save":
            return try saveSummary(decoder.decode(SummaryInput.self, from: data))
        case "summary_delete":
            return try deleteSummary(decoder.decode(SummaryTarget.self, from: data))
        case "note_add":
            return try addNote(decoder.decode(NewNote.self, from: data))
        case "note_delete":
            struct NoteTarget: Decodable { let noteId: Int64 }
            let id = try decoder.decode(NoteTarget.self, from: data).noteId
            try store.deleteNote(id: id)
            return ["id": id, "deleted": true] as [String: Any]
        case "stop": stop()
        case "shutdown":
            stop()
            return ["bye": true]
        case "set_mode":
            struct Mode: Decodable { let mode: RecordingMode }
            let previousMode = mode
            let wasListening = detector != nil
            mode = try decoder.decode(Mode.self, from: data).mode
            do {
                try reconcile()
            } catch {
                mode = previousMode
                if wasListening, detector == nil { try? startListening() }
                throw error
            }
        case "set_mute_mic":
            struct Mute: Decodable { let muted: Bool }
            let previousMuted = recorder.isMicrophoneMuted
            let wasListening = detector != nil
            recorder.isMicrophoneMuted = try decoder.decode(Mute.self, from: data).muted
            do {
                try reconcile()
            } catch {
                recorder.isMicrophoneMuted = previousMuted
                if wasListening, detector == nil { try? startListening() }
                else { try? reconcile() }
                throw error
            }
        case "list_devices":
            return AudioDevices.inputs().map { device -> [String: Any] in
                ["id": device.id, "name": device.name, "isDefault": device.isDefault, "isInput": true]
            }
        case "todo_add":
            return try addTodo(decoder.decode(NewTodo.self, from: data))
        case "todo_toggle", "todo_delete":
            struct Target: Decodable {
                let todoId: String?
                let source: String
                let isDone: Bool?
            }
            let target = try decoder.decode(Target.self, from: data)
            // Flat requests can use the todo ID itself for correlation.
            let id = target.todoId ?? requestID
            if cmd == "todo_delete" {
                return ["id": id, "deleted": try changeTodo(id, source: target.source, done: nil)] as [String: Any]
            }
            guard let done = target.isDone else { throw CommandError("必须指定 isDone") }
            let updated = try changeTodo(id, source: target.source, done: done)
            return ["id": id, "isDone": done, "updated": updated] as [String: Any]
        default: throw CommandError("未知命令：\(cmd)")
        }
        let external = isExternalDesktopAppRunning()
        if external, detector != nil { stop() }
        let permission = microphonePermission()
        let muted = recorder.isMicrophoneMuted
        return [
            "controllable": true, "source": "daemon", "running": detector != nil,
            "mode": mode.rawValue, "mutedMic": muted,
            "micLevel": muted ? 0 : min(1, max(0, (mic.value + 60) / 60)),
            "systemLevel": min(1, max(0, system.value)),
            "activeMeetingName": meeting?.app.displayName as Any,
            "micPermission": permission == "unknown" ? "unsupported" : permission,
            "modelStatus": modelStatus, "modelProgress": modelProgress as Any,
            "hasInputDevice": !AudioDevices.inputs().isEmpty, "externalAppRunning": external,
            "pendingChunks": (try? store.chunksWithoutTranscript()) ?? 0,
            "lastCallEndedAtMs": lastCallEndedAtMS as Any
        ] as [String: Any]
    }

    private func makeCaptureSource() throws -> (CaptureSource, Bool) {
        if let replay = ProcessInfo.processInfo.environment["EARPIECE_REPLAY_AUDIO"], !replay.isEmpty {
            return (try FileCaptureSource(fileURL: URL(fileURLWithPath: replay), speed: 1, repeatForever: false), false)
        }
        if recorder.isMicrophoneMuted, AudioDevices.inputs().isEmpty {
            return (SilentCaptureSource(), true)
        }
        return (EngineCaptureSource(deviceUID: settings.inputDeviceUID), false)
    }

    private func reconcile() throws {
        guard detector != nil else { return }
        guard !isExternalDesktopAppRunning() else { stop(); return }
        guard mode == .continuous || meeting != nil else {
            stopCapture()
            return
        }
        recorder.activeMeetingLabel = meeting?.app.displayName
        let useSystem = recorder.isMicrophoneMuted || settings.systemAudioMode == .always
            || (settings.systemAudioMode == .autoInMeeting && meeting != nil)
        do {
            if useSystem {
                let scope = SystemAudioTap.Scope.filteredCalls(excludeIdleBrowsers: meeting != nil && meeting?.app != .otherCall)
                // AudioRecorder only silences the microphone while the mixer is active.
                if recorder.isMicrophoneMuted && tap.activeScope != scope { stopCapture() }
                try tap.start(scope: scope)
            } else {
                tap.stop()
                system.update(0)
            }
            if !recorder.isMicrophoneMuted && usingSilentSource && recorder.isRecording {
                stopCapture()
            }
            if !recorder.isRecording {
                let (source, isSilent) = try makeCaptureSource()
                try recorder.start(using: source)
                usingSilentSource = isSilent
            }
            startLiveIfReady()
        } catch {
            stop()
            throw error
        }
    }

    private func stopCapture() {
        usingSilentSource = false
        livePreparation?.cancel()
        livePreparation = nil
        if micLive.isActive {
            micLive.stop()
            peerLive.stop()
            snapshotTask?.cancel()
            snapshotTask = nil
            lines.removeAll()
            if !isExternalDesktopAppRunning() {
                try? FileManager.default.removeItem(at: StorageLayout.liveTranscriptURL)
            }
        }
        recorder.stop()
        tap.stop()
        mic.update(-100)
        system.update(0)
    }

    func stop() {
        appMonitor?.cancel()
        appMonitor = nil
        detector?.stop()
        detector = nil
        meeting = nil
        stopCapture()
    }

    private struct SummaryInput: Decodable {
        struct Item: Decodable {
            let id: String?
            let owner: String?
            let task: String
            let segmentId: Int64?
            let timeMs: Int64?
        }
        let day: String
        let conversationStartMs: Int64
        let conversationEndMs: Int64?
        let title: String
        let summary: String
        let keyPoints: [String]?
        let actionItems: [Item]?
        let model: String?
    }

    private func saveSummary(_ input: SummaryInput) throws -> [String: Any] {
        let day = input.day
        let start = input.conversationStartMs
        guard let midnight = DayTime.dayStartMS(forDay: day), DayTime.dayKey(forMS: midnight) == day
        else { throw CommandError("纪要日期无效") }
        let incoming = try (input.actionItems ?? []).map { item in
            let task = item.task.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !task.isEmpty else { throw CommandError("待办内容不能为空") }
            return ActionItem(id: item.id ?? UUID().uuidString, owner: item.owner ?? "我",
                              task: task, timeMS: item.timeMs, segmentID: item.segmentId)
        }
        var response: [String: Any] = [:]
        try store.transaction {
            let existing = try store.conversationSummaries(onDay: day).first { $0.conversationStartMS == start }
            let end = try input.conversationEndMs ?? existing?.conversationEndMS
                ?? store.segments(onDay: day).lazy.filter { $0.startMS >= start }.map(\.endMS).max() ?? start
            guard end >= start else { throw CommandError("纪要结束时间早于开始时间") }
            let merged = ConversationSummaryRecord.reconcileActionItems(
                incoming: incoming, previous: existing, filterDismissed: true
            )
            try store.upsertConversationSummary(ConversationSummaryRecord(
                day: day, conversationStartMS: start, conversationEndMS: end,
                title: input.title, summary: input.summary, keyPoints: input.keyPoints ?? [],
                actionItems: merged.actionItems, dismissedActionTasks: merged.dismissedActionTasks,
                model: input.model ?? "dsh"
            ))
            response = ["day": day, "conversationStartMs": start, "conversationEndMs": end,
                        "title": input.title, "todoCount": merged.actionItems.count]
        }
        return response
    }

    private struct SummaryTarget: Decodable {
        let day: String
        let conversationStartMs: Int64
    }

    private func deleteSummary(_ input: SummaryTarget) throws -> [String: Any] {
        guard let midnight = DayTime.dayStartMS(forDay: input.day), DayTime.dayKey(forMS: midnight) == input.day
        else { throw CommandError("纪要日期无效") }
        try store.deleteConversationSummary(day: input.day, conversationStartMS: input.conversationStartMs)
        return ["day": input.day, "conversationStartMs": input.conversationStartMs, "deleted": true]
    }

    private struct NewNote: Decodable {
        let text: String
        let day: String?
        let conversationStartMs: Int64?
    }

    private func addNote(_ input: NewNote) throws -> [String: Any] {
        let text = input.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw CommandError("速记内容不能为空") }
        let day = input.day ?? DayTime.dayKey(for: Date())
        guard day.count == 10, let start = DayTime.dayStartMS(forDay: day),
              DayTime.dayKey(forMS: start) == day else { throw CommandError("速记日期无效") }
        var note = NoteRecord(createdMS: DayTime.nowMS(), day: day, text: text, conversationStartMS: input.conversationStartMs)
        try store.insertNote(&note)
        return [
            "id": note.id, "day": note.day, "createdMs": note.createdMS,
            "text": note.text, "conversationStartMs": note.conversationStartMS as Any
        ]
    }

    private struct NewTodo: Decodable {
        let task: String
        let owner: String?
        let day: String?
        let sourceTitle: String?
        let conversationStartMs: Int64?
    }

    private func addTodo(_ input: NewTodo) throws -> [String: Any] {
        let task = input.task.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !task.isEmpty else { throw CommandError("待办内容不能为空") }
        let day = input.day ?? DayTime.dayKey(for: Date())
        guard day.count == 10, let start = DayTime.dayStartMS(forDay: day),
              DayTime.dayKey(forMS: start) == day else { throw CommandError("待办日期无效") }
        let owner = input.owner?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let item = ManualTodoRecord(
            task: task, owner: owner.isEmpty ? "我" : owner, day: day,
            sourceTitle: input.sourceTitle, conversationStartMS: input.conversationStartMs
        )
        try store.updateManualTodos { $0.insert(item, at: 0) }
        return [
            "id": item.id, "source": "manual", "task": item.task, "owner": item.owner,
            "day": item.day, "isDone": item.isDone, "timeMs": item.createdMS, "segmentId": NSNull(),
            "sourceTitle": item.sourceTitle as Any, "conversationStartMs": item.conversationStartMS as Any
        ]
    }

    // nil deletes the item. Keep each read/modify/write on one Store transaction.
    private func changeTodo(_ id: String, source: String, done: Bool?) throws -> Bool {
        var changed = false
        switch source {
        case "manual":
            try store.updateManualTodos { items in
                guard let index = items.firstIndex(where: { $0.id == id }) else { return }
                if let done { items[index].isDone = done }
                else { items.remove(at: index) }
                changed = true
            }
        case "ai":
            try store.transaction {
                let summaries = try store.recentConversationSummaries(limitDays: 0)
                guard let summary = summaries.first(where: { $0.actionItems.contains { $0.id == id } }) else { return }
                if let done {
                    changed = try store.setActionItemDone(
                        day: summary.day, conversationStartMS: summary.conversationStartMS,
                        actionItemID: id, isDone: done
                    )
                } else {
                    changed = try store.deleteActionItem(
                        day: summary.day, conversationStartMS: summary.conversationStartMS, actionItemID: id
                    )
                }
            }
        default: throw CommandError("未知待办来源：\(source)")
        }
        return changed
    }
}

/// 20 ms zero-amplitude capture clock used when the user explicitly enables listen-only mute
/// (`闭麦听会`) on a headless Mac mini that has no physical microphone connected.
private final class SilentCaptureSource: CaptureSource, @unchecked Sendable {
    let deviceName = "仅系统声音（闭麦）"
    let format = AudioSettings.pcmFormat
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "earpiece.daemon.silent-source")
    private var timer: DispatchSourceTimer?

    func start(_ handler: @escaping @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void) throws {
        stop()
        let frames: AVAudioFrameCount = 320
        var samplePosition: AVAudioFramePosition = 0
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now(), repeating: .milliseconds(20))
        source.setEventHandler { [format] in
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return }
            buffer.frameLength = frames
            if let channel = buffer.floatChannelData?[0] {
                memset(channel, 0, Int(frames) * MemoryLayout<Float>.size)
            }
            let time = AVAudioTime(sampleTime: samplePosition, atRate: format.sampleRate)
            samplePosition += AVAudioFramePosition(frames)
            handler(buffer, time)
        }
        lock.withLock { timer = source }
        source.resume()
    }

    func stop() {
        let active = lock.withLock { () -> DispatchSourceTimer? in
            let current = timer
            timer = nil
            return current
        }
        active?.cancel()
    }
}
