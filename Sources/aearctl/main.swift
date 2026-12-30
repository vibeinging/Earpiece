import AVFoundation
import Foundation
import AearAudio
import AearCore

// Exit codes: 0 success, 1 the task failed, 2 the command line was wrong.

let optionValues: Set<String> = ["--seconds", "--out", "--chunk-seconds", "--locale", "--engine", "--timeout", "--input", "--from", "--speed", "--day", "--data-dir", "--start-ms"]

struct Arguments {
    let rest: [String]

    func value(_ name: String) -> String? {
        guard let index = rest.firstIndex(of: name), index + 1 < rest.count else { return nil }
        return rest[index + 1]
    }

    func flag(_ name: String) -> Bool { rest.contains(name) }

    var positional: [String] {
        var skip = false
        return rest.filter { argument in
            if skip {
                skip = false
                return false
            }
            if optionValues.contains(argument) {
                skip = true
                return false
            }
            return !argument.hasPrefix("--")
        }
    }
}

func usage() {
    print("""
    aearctl — 耳返 Earpiece v0.2.1 的命令行验证工具

    probe [--locale zh-CN] [--json]        转写引擎、语言包、麦克风权限和输入设备
    setup [--locale zh-CN]                 下载并安装语言包
    models [--locale zh-CN] [--json]       语言包状态
    record --seconds 20 [--out DIR] [--chunk-seconds 300] [--json]
           [--from FILE [--speed 1]]      不用麦克风，把一个音频文件当输入设备回放（0 = 不限速）
    transcribe <file>... [--locale zh-CN] [--engine speech|dictation|sf] [--timeout 900] [--json] [--verbose]
                       [--detector off|low|medium|high] [--no-skip] [--no-filter]
                          [--input auto|int16File|floatFile|convertedBuffers]  诊断用：换一种喂音频的方式
    authorize                              请求麦克风和语音识别授权并显示结果
    agents                                 找到本机的 agent 命令行
    recover <dir>...                       把崩溃或强退后残留的录音块补压完
    drain <data-dir>                       把一个数据目录里等着转写的录音块转完并更新每日转写文件
    export [--day YYYY-MM-DD] [--data-dir DIR]
                                           把数据库里的转写同步导出到 transcripts/YYYY-MM-DD/
    export-skill [--out DIR] [--data-dir DIR]
                                           导出供外部 Agent 使用的 earpiece Skill（默认到 ~/.agents/skills/earpiece）
    summarize [--day YYYY-MM-DD] [--start-ms MS] [--data-dir DIR] [--json]
                                           使用当前已配置的 AI 模型重新生成指定场次或当天的五段式会议纪要
    daemon [--data-dir DIR]                通过标准输入输出控制录音和待办（NDJSON）
    mcp [--data-dir DIR]                   以标准 stdio JSON-RPC 2.0 启动耳返 MCP Server（供 Codex / Claude Code / Cursor 接入）
    """)
}

func yes(_ value: Bool) -> String { value ? "是" : "否" }

func encode<T: Encodable>(_ value: T) -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    guard let data = try? encoder.encode(value) else { return "{}" }
    return String(decoding: data, as: UTF8.self)
}

func note(_ text: String, newline: Bool = true) {
    FileHandle.standardError.write(Data((newline ? text + "\n" : text).utf8))
}

final class ProgressPrinter: @unchecked Sendable {
    private let lock = NSLock()
    private var lastStep = -1

    func show(_ fraction: Double) {
        let step = Int(fraction * 20)
        lock.lock()
        defer { lock.unlock() }
        guard step != lastStep else { return }
        lastStep = step
        note(String(format: "下载 %3.0f%%", fraction * 100))
    }
}

let raw = Array(CommandLine.arguments.dropFirst())
guard let command = raw.first else {
    usage()
    exit(2)
}
let arguments = Arguments(rest: Array(raw.dropFirst()))
let locale = Locale(identifier: arguments.value("--locale") ?? "zh-CN")

func microphonePermission() -> String {
    let permission = AVAudioApplication.shared.recordPermission
    switch permission {
    case .granted: return "granted"
    case .denied: return "denied"
    case .undetermined: return "undetermined"
    @unknown default: return "unknown"
    }
}

func printStatus(_ status: SpeechStatus) {
    print("SpeechTranscriber：\(status.speechTranscriberAvailable ? "可用" : "不可用")")
    for (title, support, formats) in [
        ("SpeechTranscriber", status.speechTranscriber, status.speechTranscriberFormats),
        ("DictationTranscriber", status.dictationTranscriber, status.dictationTranscriberFormats),
        ("SFSpeechRecognizer", status.sfSpeechRecognizer, []),
    ] {
        print("\(status.locale) \(title)：支持 \(yes(support.supported)) · 已安装 \(yes(support.installed)) · 语言包 \(support.assetStatus) · 待下载 \(yes(support.needsDownload))")
        if !formats.isEmpty { print("  兼容格式：\(formats.joined(separator: "，"))") }
    }
    print("已预留语言：\(status.reservedLocales.joined(separator: "，"))")
}

/// 请求麦克风和语音识别授权（弹系统对话框），并显示结果。
func authorize() async -> Int32 {
    let before = await SpeechEngine.authorization(request: false)
    let after = await SpeechEngine.authorization(request: true)
    _ = await AVAudioApplication.requestRecordPermission()
    print("语音识别权限：\(before) → \(after)")
    print("麦克风权限：\(microphonePermission())")
    return after == "authorized" && microphonePermission() == "granted" ? 0 : 1
}

func probe() async -> Int32 {
    let status = await SpeechEngine.status(for: locale)
    if arguments.flag("--json") {
        var report: [String: Any] = ["speech": status]
        report["microphonePermission"] = microphonePermission()
        report["speechRecognition"] = await SpeechEngine.authorization(request: false)
        report["defaultInput"] = AudioDevices.defaultInputName
        report["inputs"] = AudioDevices.inputs().map { ["id": $0.id, "name": $0.name, "manufacturer": $0.manufacturer, "transport": $0.transport] }
        if JSONSerialization.isValidJSONObject(report), let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
            print(String(decoding: data, as: UTF8.self))
        }
        return 0
    }
    printStatus(status)
    print("麦克风权限（当前进程）：\(microphonePermission())")
    print("语音识别权限（当前进程）：\(await SpeechEngine.authorization(request: false))")
    print("默认输入设备：\(AudioDevices.defaultInputName)")
    let devices = AudioDevices.inputs()
    let defaultName = AudioDevices.defaultInputName
    print("输入设备（* 为系统默认）：")
    for device in devices.isEmpty ? [] : devices {
        print("  \(device.name == defaultName ? "*" : " ") \(device.name)　[\(device.manufacturer)] \(device.transport)")
    }
    if devices.isEmpty { print("  （没有输入设备）") }
    if AudioDevices.physicalInputs().isEmpty {
        print("注意：没有物理麦克风。Mac mini 没有内置麦克风，需要连接一个（USB 麦克风、带麦的耳机等）才能录音。")
    }
    return 0
}

/// 下载并安装语言包，然后报告状态。装过就只报告。
func setup() async -> Int32 {
    let before = await SpeechEngine.status(for: locale)
    if before.needsSetup {
        do {
            let printer = ProgressPrinter()
            try await SpeechEngine.installAssets(for: locale) { fraction in printer.show(fraction) }
            print("语言包安装完成")
        } catch {
            print("语言包安装失败：\(error.localizedDescription)")
            return 1
        }
    }
    let status = await SpeechEngine.status(for: locale)
    if arguments.flag("--json") {
        print(encode(status))
    } else {
        printStatus(status)
    }
    return status.isReady ? 0 : 1
}

extension SpeechStatus {
    var needsSetup: Bool {
        (speechTranscriber.supported && speechTranscriber.needsDownload)
            || (dictationTranscriber.supported && dictationTranscriber.needsDownload)
    }
    var isReady: Bool {
        speechTranscriber.installed || dictationTranscriber.installed || sfSpeechRecognizer.installed
    }
}

func models() async -> Int32 {
    let status = await SpeechEngine.status(for: locale)
    if arguments.flag("--json") {
        print(encode(status))
    } else {
        printStatus(status)
    }
    return status.isReady ? 0 : 1
}

// MARK: - record

final class ChunkCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [SealedChunk] = []
    private var problems: [String] = []

    func add(_ chunk: SealedChunk) {
        lock.lock()
        storage.append(chunk)
        lock.unlock()
    }

    func note(_ problem: String) {
        lock.lock()
        problems.append(problem)
        lock.unlock()
    }

    var chunks: [SealedChunk] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    var issues: [String] {
        lock.lock()
        defer { lock.unlock() }
        return problems
    }
}

final class LevelTap: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Float = -100

    func update(_ db: Float) {
        lock.lock()
        stored = db
        lock.unlock()
    }

    var value: Float {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

func record() async -> Int32 {
    let seconds = Double(arguments.value("--seconds") ?? "20") ?? 20
    let chunkSeconds = Double(arguments.value("--chunk-seconds") ?? "300") ?? 300
    let speed = Double(arguments.value("--speed") ?? "1") ?? 1
    let out = URL(fileURLWithPath: arguments.value("--out") ?? NSTemporaryDirectory() + "earpiece-recordings", isDirectory: true)
    let json = arguments.flag("--json")
    let collector = ChunkCollector()
    let level = LevelTap()
    let keepAwake = KeepAwake()
    keepAwake.begin(reason: "耳返 录音测试")
    let recorder = AudioRecorder(options: .init(outputDirectory: out, chunkSeconds: chunkSeconds))
    recorder.onEvent = { event in
        switch event {
        case .chunkSealed(let chunk):
            collector.add(chunk)
            if !json { note("封块 \(chunk.fileURL.path)  \(chunk.durationMS) ms  \(chunk.byteCount) 字节  丢弃 \(chunk.droppedFrames) 帧") }
        case .backlogDropped(let frames):
            collector.note("写入积压，丢弃 \(frames) 帧")
        case .error(let message):
            collector.note("录音错误：\(message)")
        default:
            break
        }
    }
    recorder.onLevel = { db in level.update(db) }
    var live: LiveTranscriber?
    let liveStarted = Date()
    if arguments.flag("--live") {
        let transcriber = LiveTranscriber(locale: locale)
        transcriber.onUpdate = { finalized, volatile in
            let dt = String(format: "%.2fs", Date().timeIntervalSince(liveStarted))
            if let v = volatile { note("\n[实时草稿 +\(dt)] \(v.text)") }
            else if let last = finalized.last { note("\n[实时定稿 +\(dt)] \(last.text)") }
        }
        recorder.onChunkStarted = { startMS in transcriber.start(anchorMS: startMS) }
        recorder.onLivePCM = { buffer in transcriber.feed(buffer) }
        live = transcriber
    }
    defer { live?.stop() }

    do {
        if let path = arguments.value("--from") {
            let source = try FileCaptureSource(fileURL: URL(fileURLWithPath: path), speed: speed)
            try recorder.start(using: source)
        } else {
            try recorder.start()
        }
    } catch {
        print("无法开始：\(error.localizedDescription)")
        return 1
    }
    let started = Date()
    while Date().timeIntervalSince(started) < seconds {
        try? await Task.sleep(nanoseconds: 200_000_000)
        if !json {
            let current = level.value
            let bars = max(0, min(10, Int(((current + 60) / 60) * 10)))
            let meter = String(repeating: "█", count: bars) + String(repeating: "░", count: 10 - bars)
            note(String(format: "\r%@ %6.1f dB  %5.1fs / %.0fs  ", meter, current, Date().timeIntervalSince(started), seconds), newline: false)
        }
    }
    if !json { note("") }
    recorder.stop()
    keepAwake.end()

    let chunks = collector.chunks
    if json {
        print(encode(RecordReport(chunks: chunks, issues: collector.issues)))
    } else {
        for chunk in chunks {
            print("文件 \(chunk.fileURL.path)  开始 \(DayTime.clockString(forMS: chunk.startMS))  时长 \(DayTime.durationString(ms: chunk.durationMS))  \(chunk.byteCount) 字节  设备 \(chunk.deviceName)")
        }
        for issue in collector.issues { print("注意：\(issue)") }
    }
    return chunks.isEmpty ? 1 : 0
}

struct RecordReport: Encodable {
    let chunks: [SealedChunk]
    let issues: [String]
}

// MARK: - transcribe

func transcribe() async -> Int32 {
    let files = arguments.positional
    guard !files.isEmpty else {
        usage()
        return 2
    }
    let kind = arguments.value("--engine").flatMap { raw -> SpeechEngineKind? in
        switch raw.lowercased() {
        case "speech": return .speechTranscriber
        case "dictation": return .dictationTranscriber
        case "sf", "sfspeech": return .sfSpeechRecognizer
        default: return SpeechEngineKind(rawValue: raw)
        }
    }
    var engine = SpeechEngine(locale: locale, kind: kind, timeoutSeconds: Double(arguments.value("--timeout") ?? "900") ?? 900)
    if let mode = arguments.value("--input").flatMap(SpeechEngine.InputMode.init(rawValue:)) {
        engine.inputMode = mode
    }
    engine.verbose = arguments.flag("--verbose")
    if arguments.flag("--no-skip") { engine.skipsSilentChunks = false }
    if arguments.flag("--no-filter") { engine.filtersNoise = false }
    switch arguments.value("--detector") {
    case "off": engine.detectorSensitivity = nil
    case "low": engine.detectorSensitivity = .low
    case "medium": engine.detectorSensitivity = .medium
    case "high": engine.detectorSensitivity = .high
    default: break
    }
    var failed = false
    for path in files {
        do {
            let result = try await engine.transcribe(fileURL: URL(fileURLWithPath: path))
            if arguments.flag("--json") {
                print(encode(result))
                continue
            }
            print("\(path)：\(result.engine.displayName)  输入 \(engine.inputMode.rawValue)  时长 \(DayTime.durationString(ms: result.durationMS))  转写耗时 \(Double(result.elapsedMS) / 1000)s  \(result.segments.count) 段"
                + (result.skippedRecognition ? "  （没有人声，未调用识别器）" : "")
                + (result.droppedSegments > 0 ? "  丢弃噪声 \(result.droppedSegments) 段" : ""))
            for segment in result.segments {
                print("[\(DayTime.clockString(forOffsetMS: segment.startMS)) – \(DayTime.clockString(forOffsetMS: segment.endMS))] \(segment.text)")
            }
            if arguments.flag("--verbose") {
                for line in result.details { print("  " + line) }
            }
        } catch {
            print("\(path)：\(error.localizedDescription)")
            if arguments.flag("--verbose") {
                let nsError = error as NSError
                print("  domain=\(nsError.domain) code=\(nsError.code)")
                for (key, value) in nsError.userInfo { print("  \(key): \(value)") }
            }
            failed = true
        }
    }
    return failed ? 1 : 0
}

// MARK: - recover

/// Compresses the live PCM chunks a crash or force quit left behind.
func recover() -> Int32 {
    let directories = arguments.positional
    guard !directories.isEmpty else {
        usage()
        return 2
    }
    var failed = false
    for path in directories {
        let result = ChunkTranscoder.recover(in: URL(fileURLWithPath: path, isDirectory: true))
        for url in result.compressed {
            print("\(url.path)：已补压  \(ChunkWriter.size(of: url)) 字节")
        }
        for url in result.remaining {
            print("\(url.path)：仍无法压缩，保留待下次处理")
        }
        if result.compressed.isEmpty, result.remaining.isEmpty { print("\(path)：没有待恢复的录音块") }
        failed = failed || !result.remaining.isEmpty
    }
    return failed ? 1 : 0
}

// MARK: - drain

final class TranscriptTally: @unchecked Sendable {
    private let lock = NSLock()
    private var transcribed = 0
    private var silent = 0
    private var sentences = 0
    private var failures: [String] = []

    func note(_ event: TranscriptionEvent) {
        lock.lock()
        defer { lock.unlock() }
        switch event {
        case .finished(_, let state, let count):
            sentences += count
            if state == .empty { silent += 1 } else { transcribed += 1 }
        case .failed(_, let reason):
            failures.append(reason)
        }
    }

    var report: (transcribed: Int, silent: Int, sentences: Int, failures: [String]) {
        lock.lock()
        defer { lock.unlock() }
        return (transcribed, silent, sentences, failures)
    }
}

/// Transcribes what a data folder has waiting, exactly the way the app does, and reports the
/// outcome. For verification runs: the app asks for speech recognition in its own name.
func drain() async -> Int32 {
    guard let path = arguments.positional.first else {
        usage()
        return 2
    }
    let root = URL(fileURLWithPath: path, isDirectory: true)
    let store: Store
    do {
        store = try Store(url: root.appendingPathComponent("earpiece.sqlite3"))
    } catch {
        print("打不开 \(root.path) 里的数据库：\(error.localizedDescription)")
        return 1
    }
    let queue = TranscriptionQueue(store: store, transcriber: SpeechEngine(locale: locale))
    let tally = TranscriptTally()
    await queue.setEventHandler { tally.note($0) }
    let waiting = await queue.pendingCount()
    print("等待转写：\(waiting) 块")
    let started = Date()
    await queue.run()
    let result = tally.report
    let left = await queue.pendingCount()
    _ = try? DayExporter.syncAllDays(from: store, to: root.appendingPathComponent("transcripts", isDirectory: true))
    print("转出文字 \(result.transcribed) 块（\(result.sentences) 句），没有语音 \(result.silent) 块，失败 \(result.failures.count) 块，用时 \(Int(Date().timeIntervalSince(started))) 秒")
    for reason in Set(result.failures) { print("  失败原因：\(reason)") }
    if left > 0 { print("还剩 \(left) 块没转") }
    return result.failures.isEmpty && left == 0 ? 0 : 1
}

// MARK: - agents

struct AgentCandidate {
    let name: String
    let paths: [String]
    let interpreter: String?
}

func run(_ launchPath: String, _ arguments: [String], timeout: Double = 15) -> (code: Int32, output: String)? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: launchPath)
    process.arguments = arguments
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = Pipe()
    do {
        try process.run()
    } catch {
        return nil
    }
    let done = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
        process.waitUntilExit()
        done.signal()
    }
    guard done.wait(timeout: .now() + timeout) == .success else {
        process.terminate()
        return nil
    }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    return (process.terminationStatus, String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
}

func agents() -> Int32 {
    let home = NSHomeDirectory()
    let candidates = [
        AgentCandidate(name: "ZCode", paths: ["/Applications/ZCode.app/Contents/Resources/glm/zcode.cjs"], interpreter: "/opt/homebrew/bin/node"),
        AgentCandidate(name: "Claude Code", paths: ["/opt/homebrew/bin/claude", home + "/.local/bin/claude"], interpreter: nil),
        AgentCandidate(name: "Codex", paths: ["/opt/homebrew/bin/codex"], interpreter: nil),
    ]
    for candidate in candidates {
        guard let path = candidate.paths.first(where: { FileManager.default.isExecutableFile(atPath: $0) || FileManager.default.fileExists(atPath: $0) }) else {
            print("\(candidate.name)：未找到")
            continue
        }
        let version: String
        if let interpreter = candidate.interpreter {
            version = run(interpreter, [path, "--version"]).map { $0.output } ?? "（版本查询超时）"
        } else {
            version = run(path, ["--version"]).map { $0.output } ?? "（版本查询超时）"
        }
        print("\(candidate.name)：\(path)\n  版本 \(version.split(separator: "\n").first.map(String.init) ?? "")")
    }
    return 0
}

// MARK: - export & export-skill

func exportTranscripts() -> Int32 {
    let dataDir = arguments.value("--data-dir").map { URL(fileURLWithPath: $0, isDirectory: true) } ?? StorageLayout.applicationSupportDirectory
    let store: Store
    do {
        store = try Store(url: dataDir.appendingPathComponent("earpiece.sqlite3"))
    } catch {
        print("打不开数据库：\(error.localizedDescription)")
        return 1
    }
    let outRoot = dataDir.appendingPathComponent("transcripts", isDirectory: true)
    do {
        if let day = arguments.value("--day") {
            _ = try? store.reconcileOverlappingSegments(onDay: day)
            if let output = try DayExporter.syncDay(day, from: store, to: outRoot) {
                print("已导出 \(day)（\(output.sentenceCount) 句）：\(output.directory.path)")
            } else {
                print("\(day) 没有可导出的转写文字")
            }
        } else {
            _ = try? store.reconcileAllOverlappingDays()
            let outputs = try DayExporter.syncAllDays(from: store, to: outRoot)
            print("已同步 \(outputs.count) 天的转写到：\(outRoot.path)")
        }
        return 0
    } catch {
        print("导出转写失败：\(error.localizedDescription)")
        return 1
    }
}

func exportSkill() -> Int32 {
    let dataDir = arguments.value("--data-dir").map { URL(fileURLWithPath: $0, isDirectory: true) } ?? StorageLayout.applicationSupportDirectory
    let destination: URL
    if let out = arguments.value("--out") {
        destination = URL(fileURLWithPath: out, isDirectory: true)
    } else {
        destination = SkillExporter.defaultInstallDirectory
    }
    var recordingsDir: URL?
    var customSkill: String?
    if let store = try? Store(url: dataDir.appendingPathComponent("earpiece.sqlite3")) {
        let loaded = SettingsStore(store: store).load()
        recordingsDir = loaded.primaryLocation.resolve()
        customSkill = loaded.customSkillMarkdown
        _ = try? store.reconcileAllOverlappingDays()
        _ = try? DayExporter.syncAllDays(from: store, to: dataDir.appendingPathComponent("transcripts", isDirectory: true))
    }
    do {
        let output = try SkillExporter.export(
            to: destination,
            config: .init(dataDirectory: dataDir, recordingsDirectory: recordingsDir, customSkillMarkdown: customSkill)
        )
        print("已导出 Skill：\(output.directory.path)")
        print("  SKILL.md: \(output.skillMarkdown.path)")
        print("  查询脚本: \(output.readerScript.path)")
        return 0
    } catch {
        print("导出 Skill 失败：\(error.localizedDescription)")
        return 1
    }
}

func summarizeMeetings() async -> Int32 {
    let dataDir = arguments.value("--data-dir").map { URL(fileURLWithPath: $0, isDirectory: true) } ?? StorageLayout.applicationSupportDirectory
    let day = arguments.value("--day") ?? DayTime.dayKey(for: Date())
    let targetStartMS: Int64?
    if let rawStart = arguments.value("--start-ms") {
        guard let parsed = Int64(rawStart) else {
            note("--start-ms 需要毫秒整数")
            return 2
        }
        targetStartMS = parsed
    } else {
        targetStartMS = nil
    }
    let store: Store
    do {
        store = try Store(url: dataDir.appendingPathComponent("earpiece.sqlite3"))
    } catch {
        note("打不开数据库：\(error.localizedDescription)")
        return 1
    }
    let llm = SettingsStore(store: store).load().llm
    let apiKey = llm.requiresAPIKey ? KeychainSecret.load(account: LLMClient.keychainAccount) : nil
    guard llm.isReady(apiKey: apiKey) else {
        note("AI 模型未启用或缺少配置")
        return 1
    }
    do {
        let segments = try store.segments(onDay: day)
        let chunks = try store.chunks(onDay: day)
        let chunkOrigins = Dictionary(uniqueKeysWithValues: chunks.map { ($0.id, $0.origin) })
        let callEvents = (try? store.callDetectionTimestampsMS(onDay: day, chunks: chunks)) ?? []
        let callChunkIDs = ConversationGrouper.inferCallChunkIDs(
            segments: segments,
            chunks: chunks,
            callEventTimesMS: callEvents
        )
        let conversations = ConversationGrouper.group(
            segments,
            callChunkIDs: callChunkIDs,
            chunkOrigins: chunkOrigins,
            callEventTimesMS: callEvents
        )
        let targets: [Conversation]
        if let targetStartMS {
            targets = conversations.filter { $0.startMS == targetStartMS || ($0.startMS <= targetStartMS && $0.endMS >= targetStartMS) }
        } else {
            targets = conversations.filter { $0.segments.count >= 2 }
        }
        guard !targets.isEmpty else {
            note("\(day) 未找到匹配的会议场次")
            return 1
        }
        let allNotes = (try? store.notes(onDay: day)) ?? []
        let existing = (try? store.conversationSummaries(onDay: day)) ?? []
        let existingMap = Dictionary(uniqueKeysWithValues: existing.map { ($0.conversationStartMS, $0) })
        var saved: [ConversationSummaryRecord] = []
        for conv in targets {
            let notes = allNotes.filter { $0.conversationStartMS == conv.startMS }
            let draft = try await LLMClient.summarizeConversation(
                conv,
                notes: notes,
                settings: llm,
                apiKey: apiKey
            )
            let reconciled = ConversationSummaryRecord.reconcileActionItems(
                incoming: draft.actionItems,
                previous: existingMap[conv.startMS],
                filterDismissed: false
            )
            let record = ConversationSummaryRecord(
                day: day,
                conversationStartMS: conv.startMS,
                conversationEndMS: conv.endMS,
                title: draft.title,
                summary: draft.summary,
                keyPoints: draft.keyPoints,
                actionItems: reconciled.actionItems,
                dismissedActionTasks: reconciled.dismissedActionTasks,
                model: llm.model
            )
            try store.upsertConversationSummary(record)
            saved.append(record)
        }
        if arguments.flag("--json") {
            print(encode(saved))
        } else {
            for rec in saved {
                print("=== \(rec.title) (\(rec.day) \(DayTime.clockString(forMS: rec.conversationStartMS))) ===")
                print(rec.summary)
                if !rec.actionItems.isEmpty {
                    print("\n## 待办")
                    for item in rec.actionItems {
                        print("- [\(item.isDone ? "x" : " ")] [\(item.owner)] \(item.task)")
                    }
                }
                print("")
            }
        }
        return 0
    } catch {
        note("生成纪要失败：\(error.localizedDescription)")
        return 1
    }
}

func runMCP() async -> Int32 {
    if let dir = arguments.value("--data-dir") {
        StorageLayout.useRoot(URL(fileURLWithPath: dir, isDirectory: true))
    } else {
        StorageLayout.migrateLegacyDataDirectoryIfNeeded()
    }
    do {
        let store = try Store()
        let server = EarpieceMCPServer.makeDefault(store: store)
        await server.runStdio()
        return 0
    } catch {
        note("启动 MCP Server 失败：\(error.localizedDescription)")
        return 1
    }
}

switch command {
case "probe": exit(await probe())
case "setup": exit(await setup())
case "authorize": exit(await authorize())
case "models": exit(await models())
case "record": exit(await record())
case "transcribe": exit(await transcribe())
case "agents": exit(agents())
case "recover": exit(recover())
case "drain": exit(await drain())
case "export": exit(exportTranscripts())
case "export-skill": exit(exportSkill())
case "summarize": exit(await summarizeMeetings())
case "daemon":
    if arguments.flag("--data-dir") && arguments.value("--data-dir") == nil {
        note("--data-dir 需要目录路径")
        exit(2)
    }
    exit(await runDaemon(dataDirectory: arguments.value("--data-dir")))
case "mcp": exit(await runMCP())
case "demo-seed": exit(demoSeed())
case "voiceprints": exit(await voiceprints())
case "--help", "help": usage(); exit(0)
default:
    usage()
    exit(2)
}
