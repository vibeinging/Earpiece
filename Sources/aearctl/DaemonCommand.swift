import AearAudio
import AearCore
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
    if let dataDirectory {
        StorageLayout.useRoot(URL(fileURLWithPath: dataDirectory, isDirectory: true))
    } else {
        StorageLayout.migrateLegacyDataDirectoryIfNeeded()
    }
    do {
        let daemon = try Daemon(store: Store())
        defer { daemon.stop() }
        // Keep meeting callbacks running even while the host is idle.
        while let line = await Task.detached(operation: { readLine() }).value {
            let (reply, shutdown) = daemon.dispatch(line)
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
    private var mode: RecordingMode

    init(store: Store) {
        self.store = store
        settings = SettingsStore(store: store).load()
        mode = settings.recordingMode
        recorder = AudioRecorder(options: .init(
            outputDirectory: StorageLayout.defaultRecordingsDirectory,
            chunkSeconds: Double(settings.chunkSeconds)
        ))
        tap = SystemAudioTap(mixer: recorder.systemAudioMixer)
        recorder.onLevel = { [mic] db in mic.update(db) }
        recorder.onSystemLevel = { [system] peak, _ in system.update(peak) }
        recorder.onEvent = { event in
            switch event {
            case .chunkSealed(let chunk):
                var record = ChunkRecord(
                    startMS: chunk.startMS, durationMS: chunk.durationMS, day: chunk.day,
                    filePath: chunk.fileURL.path, byteCount: chunk.byteCount,
                    deviceName: chunk.deviceName, droppedFrames: chunk.droppedFrames
                )
                do { try store.insertChunk(&record) }
                catch { note("录音入库失败：\(error.localizedDescription)") }
            case .error(let message): note(message)
            default: break
            }
        }
    }

    func dispatch(_ line: String) -> ([String: Any], Bool) {
        let data = Data(line.utf8)
        var id: Any = NSNull()
        do {
            let request = try JSONDecoder().decode(Request.self, from: data)
            id = request.id
            guard let cmd = request.cmd else { throw CommandError("缺少 cmd") }
            let payload = try execute(cmd, id: request.id, data: data)
            return (["id": id, "ok": true, "data": payload], cmd == "shutdown")
        } catch {
            return (["id": id, "ok": false, "error": error.localizedDescription], false)
        }
    }

    private func execute(_ cmd: String, id requestID: String, data: Data) throws -> Any {
        let decoder = JSONDecoder()
        switch cmd {
        case "status": break
        case "start":
            if detector == nil {
                let detector = MeetingDetector()
                self.detector = detector
                detector.start { [weak self, weak detector] meeting in
                    Task { @MainActor [weak self, weak detector] in
                        guard let self, let detector, self.detector === detector else { return }
                        self.meeting = meeting
                        do { try self.reconcile() }
                        catch { note(error.localizedDescription) }
                    }
                }
                try reconcile()
            }
        case "stop": stop()
        case "shutdown":
            stop()
            return ["bye": true]
        case "set_mode":
            struct Mode: Decodable { let mode: RecordingMode }
            mode = try decoder.decode(Mode.self, from: data).mode
            try reconcile()
        case "set_mute_mic":
            struct Mute: Decodable { let muted: Bool }
            recorder.isMicrophoneMuted = try decoder.decode(Mute.self, from: data).muted
            try reconcile()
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
        let muted = recorder.isMicrophoneMuted
        return [
            "controllable": true, "source": "daemon", "running": detector != nil,
            "mode": mode.rawValue, "mutedMic": muted,
            "micLevel": muted ? 0 : min(1, max(0, (mic.value + 60) / 60)),
            "systemLevel": min(1, max(0, system.value)),
            "activeMeetingName": meeting?.app.displayName as Any
        ] as [String: Any]
    }

    private func reconcile() throws {
        guard detector != nil else { return }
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
            if !recorder.isRecording {
                try recorder.start(using: EngineCaptureSource(deviceUID: settings.inputDeviceUID))
            }
        } catch {
            stop()
            throw error
        }
    }

    private func stopCapture() {
        recorder.stop()
        tap.stop()
        mic.update(-100)
        system.update(0)
    }

    func stop() {
        detector?.stop()
        detector = nil
        meeting = nil
        stopCapture()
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
