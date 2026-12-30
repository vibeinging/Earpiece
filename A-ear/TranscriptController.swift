import AVFoundation
import AearAudio
import AearCore
import AppKit
import Combine
import Foundation

/// Feeds finished chunks to the speech engine, keeps the active day's conversations on show,
/// and powers global search, recent previews, and manual speaker labeling.
/// Unified todo item shown in the Todo List tab, Timeline cards, and Floating Top Todo panel.
struct TodoEntry: Identifiable, Equatable {
    enum Origin: Equatable {
        case ai(day: String, conversationStartMS: Int64, actionItemID: String)
        case manual(id: String)
    }

    let id: String
    let task: String
    let owner: String
    let day: String
    let timeMS: Int64
    let conversationStartMS: Int64?
    let segmentID: Int64?
    let sourceTitle: String?
    let isDone: Bool
    let origin: Origin

    var isAI: Bool {
        if case .ai = origin { return true }
        return false
    }
}

struct SourceBadgeInfo: Equatable, Sendable {
    let symbol: String
    let label: String
    let help: String
}

/// Precomputed conversation row metadata built off `@MainActor` so scrolling the timeline
/// never loops over segments or scans device tiers during SwiftUI body evaluation.
struct ConversationItemMeta: Identifiable, Equatable, Sendable {
    let conversation: Conversation
    let meeting: CalendarMeeting?
    let sourceBadge: SourceBadgeInfo?
    let notes: [NoteRecord]
    let summary: ConversationSummaryRecord?
    let isAmbientBystander: Bool
    let isDualTrackCall: Bool
    let isNoiseSnippet: Bool
    let displayTitle: String
    let previewText: String

    var id: Int64 { conversation.id }
}

/// Isolated todo list state so todo toggles, additions, and floating overlay visibility
/// never invalidate timeline, search, or settings views.
@MainActor
final class TodoUIState: ObservableObject {
    @Published fileprivate(set) var todos: [TodoEntry] = []
    @Published fileprivate(set) var writeError: String?
    @Published var isFloatingVisible: Bool = UserDefaults.standard.bool(forKey: "aear.floatingTodoVisible")
    @Published var isFloatingPinned: Bool = UserDefaults.standard.bool(forKey: "aear.floatingTodoPinned")

    var openTodos: [TodoEntry] {
        todos.filter { !$0.isDone }
    }

    var doneTodos: [TodoEntry] {
        todos.filter { $0.isDone }
    }

    var openCount: Int {
        todos.reduce(0) { $0 + ($1.isDone ? 0 : 1) }
    }
}

/// Isolated global search state with debounced async SQLite queries.
@MainActor
final class SearchUIState: ObservableObject {
    @Published var query = ""
    @Published var daysLimit = 30
    @Published var speakerID: String?
    @Published fileprivate(set) var hits: [GlobalSearchHit] = []
    @Published fileprivate(set) var results: [SegmentRecord] = []
    @Published fileprivate(set) var isSearching = false
}

/// PCM buffers belong to the recorder and may be reused immediately after the callback.
/// Serialize starts/stops with routing, without ever hopping to the UI with a buffer.
private final class LiveAudioRouter: @unchecked Sendable {
    let liveTranscriber = LiveTranscriber(track: .mixed)
    let meLiveTranscriber = LiveTranscriber(track: .me)
    let peerLiveTranscriber = LiveTranscriber(track: .peer)
    var tracks: [LiveTranscriber] { [liveTranscriber, meLiveTranscriber, peerLiveTranscriber] }
    private let echoCanceller = DualTrackEchoCanceller()
    private let lock = NSLock()
    private var anchor: Int64?
    private var dual: Bool?
    private var receivesDualCallback = false

    func start(_ time: Int64, newChunk: Bool = false) {
        lock.withLock {
            anchor = time
            // Reset the recognizer clock at file boundaries. start() retains finalized
            // lines until the offline transcript for the preceding chunk arrives.
            if newChunk {
                echoCanceller.reset()
                for track in tracks where track.isActive { track.start(anchorMS: time) }
            }
        }
    }

    func restartActiveTracks() {
        lock.withLock {
            let now = DayTime.nowMS()
            for track in tracks where track.isActive { track.start(anchorMS: now) }
        }
    }

    func stop() {
        lock.withLock {
            anchor = nil
            dual = nil
            echoCanceller.reset()
            for track in tracks where track.isActive { track.stop() }
        }
    }

    func feed(_ mic: AVAudioPCMBuffer, system: AVAudioPCMBuffer?, active: Bool, legacy: Bool = false) {
        lock.withLock {
            // AudioRecorder also emits the legacy downmix after each dual callback.
            if legacy && receivesDualCallback { return }
            if !legacy { receivesDualCallback = true }
            guard let anchor else { return }
            if dual != active {
                let start = dual == nil ? anchor : DayTime.nowMS()
                for track in tracks where track.isActive { track.stop() }
                dual = active
                echoCanceller.reset()
                if active {
                    meLiveTranscriber.start(anchorMS: start)
                    peerLiveTranscriber.start(anchorMS: start)
                } else {
                    liveTranscriber.start(anchorMS: start)
                }
            }
            if active {
                if let system {
                    let cleanedMic = echoCanceller.process(mic: mic, reference: system)
                    meLiveTranscriber.feed(cleanedMic)
                    peerLiveTranscriber.feed(system)
                } else {
                    meLiveTranscriber.feed(mic)
                }
            } else {
                liveTranscriber.feed(mic)
            }
        }
    }
}

/// High-frequency live caption state isolated from `TranscriptController` so streaming ASR
/// words only redraw compact live caption views instead of the entire app window.
@MainActor
final class LiveTranscriptState: ObservableObject {
    @Published private(set) var finalized: [LiveUtterance] = []
    @Published private(set) var drafts: [LiveUtterance] = []
    var volatile: LiveUtterance? { drafts.last }

    var utterances: [LiveUtterance] {
        (finalized + drafts).sorted { $0.startMS < $1.startMS }
    }

    var isEmpty: Bool {
        finalized.isEmpty && volatile == nil
    }

    func update(finalized: [LiveUtterance], drafts: [LiveUtterance]) {
        if self.drafts != drafts { self.drafts = drafts }
        if self.finalized != finalized { self.finalized = finalized }
    }
}

@MainActor
final class TranscriptController: ObservableObject {
    enum Readiness: Equatable {
        case checking
        /// The speech model has to be downloaded first.
        case missingModel
        case installing(progress: Double)
        /// Speech recognition is switched off for 耳返; System Settings has to allow it.
        case notAllowed
        /// Speech recognition does not work here; the text says why.
        case unavailable(String)
        case ready
    }

    /// Shown after a manual speaker label also matched other sentences of the same day.
    struct LinkBanner: Identifiable {
        let id = UUID()
        let message: String
        let outcome: SpeakerLinker.Outcome
    }

    enum VoiceprintModelStatus: Equatable {
        case notDownloaded
        case downloading
        case ready(bytes: Int64)
        case failed(String)
    }

    enum SenseVoiceModelStatus: Equatable {
        case notDownloaded
        case downloading(progress: Double)
        case ready(bytes: Int64)
        case failed(String)
    }

    @Published private(set) var senseVoiceModelStatus: SenseVoiceModelStatus = .notDownloaded
    @Published private(set) var asrBackend: LocalASRBackend = .autoSenseVoice
    @Published private var appleReadiness: Readiness = .checking
    private var hasSenseVoiceModel = false
    private var modelRevision = 0
    private var deletingModel = false
    private var startedASR = false
    private var checkingApple = false
    var readiness: Readiness { asrBackend == .autoSenseVoice && hasSenseVoiceModel ? .ready : appleReadiness }

    private var workspaceTerms: [String] = []
    private var speakerNames: [String] = []
    private var meetingParticipantNames: [String] = []
    private var quickNotes: [String] = []
    private var glossaryCorrector: GlossaryCorrector?

    @Published var day: String {
        didSet { if day != oldValue { reload() } }
    }
    @Published private(set) var conversations: [Conversation] = []
    /// Precomputed conversations sorted newest-first for the split-view timeline list & detail pane.
    @Published private(set) var conversationItems: [ConversationItemMeta] = []
    @Published private(set) var chunkDevices: [Int64: String] = [:]
    private var dayCallChunkIDs: Set<Int64> = []
    @Published private(set) var dayNotes: [NoteRecord] = []
    @Published private(set) var dayMeetings: [CalendarMeeting] = []
    @Published private(set) var calendarAuthorized = false
    private let calendarContext = CalendarContext()
    private var todayCache: (day: String, meetings: [CalendarMeeting])?
    private var quickNotePanel: QuickNotePanelController?
    private var quickNoteHotkey: GlobalHotkey?
    @Published private(set) var daySummaries: [DaySummary] = []
    @Published private(set) var recentSegments: [SegmentRecord] = []
    @Published private(set) var latestSummary: ConversationSummaryRecord?
    @Published private(set) var speakers: [SpeakerRecord] = []
    @Published private(set) var speakerSampleCounts: [String: (enrolled: Int, labelled: Int)] = [:]
    @Published private(set) var voiceprintModelStatus: VoiceprintModelStatus = .notDownloaded
    @Published private(set) var isRelinking = false
    @Published private(set) var relinkStatusMessage: String?
    @Published private(set) var isTestingOnlineAPI = false
    @Published private(set) var onlineTestResult: (ok: Bool, message: String)?
    @Published private(set) var diarizationSettings: DiarizationSettings
    @Published private(set) var llmSettings: LLMSettings
    @Published private(set) var isLLMReady = false
    @Published private(set) var daySummariesMap: [Int64: ConversationSummaryRecord] = [:]
    @Published private(set) var summarizingConversationIDs: Set<Int64> = []
    /// Navigation request set by Search / Todo / MenuBarPopover to highlight a conversation in Records.
    @Published var requestedConversationStartMS: Int64?

    let todoState = TodoUIState()
    let search = SearchUIState()

    var todos: [TodoEntry] { todoState.todos }
    var openTodoCount: Int { todoState.openCount }
    var isFloatingTodoVisible: Bool {
        get { todoState.isFloatingVisible }
        set { todoState.isFloatingVisible = newValue }
    }
    var isFloatingTodoPinned: Bool {
        get { todoState.isFloatingPinned }
        set { todoState.isFloatingPinned = newValue }
    }
    var substantiveItems: [ConversationItemMeta] {
        conversationItems.filter { !$0.isNoiseSnippet }
    }
    var noiseItems: [ConversationItemMeta] {
        conversationItems.filter { $0.isNoiseSnippet }
    }

    @Published private(set) var refiningConversationIDs: Set<Int64> = []
    @Published var aiActionError: String?
    @Published private(set) var isTestingLLM = false
    @Published private(set) var llmTestResult: (ok: Bool, message: String)?

    /// Forwarding wrappers for legacy callers.
    var searchQuery: String {
        get { search.query }
        set { search.query = newValue }
    }
    var searchDaysLimit: Int {
        get { search.daysLimit }
        set { search.daysLimit = newValue }
    }
    var searchSpeakerID: String? {
        get { search.speakerID }
        set { search.speakerID = newValue }
    }
    var searchResults: [SegmentRecord] { search.results }

    /// Chunks recorded but not transcribed yet.
    @Published private(set) var pending = 0
    @Published private(set) var failed = 0
    @Published private(set) var playbackProblem: String?
    /// The sentence being heard right now, if any.
    @Published private(set) var nowPlayingID: Int64?
    @Published private(set) var syncedDaysCount = 0
    @Published private(set) var isSyncing = false
    @Published private(set) var syncStatusMessage: String?
    @Published private(set) var linkBanner: LinkBanner?
    @Published private(set) var isGeneratingAutoSummary = false
    @Published private(set) var recentAutoSummaryBanner: ConversationSummaryRecord?
    /// Isolated live utterances from the chunk currently being recorded (replaced once sealed).
    let live = LiveTranscriptState()

    var liveUtterances: [LiveUtterance] {
        live.utterances
    }

    var isCallActiveProvider: (@Sendable () -> Bool)? {
        get { callActiveBox.provider }
        set { callActiveBox.provider = newValue }
    }

    let player = ChunkPlayer()

    private let store: Store
    private let queue: TranscriptionQueue
    private let linker: SpeakerLinker
    let speechEngine: SpeechEngine
    private let audioRouter = LiveAudioRouter()
    private var trackLines: [LiveUtterance.SpeakerTrack: [LiveUtterance]] = [:]
    var onSpeakerLibraryChanged: (@MainActor () -> Void)?
    var onLiveTurnUpdate: (@MainActor (_ finalized: [LiveUtterance], _ volatile: LiveUtterance?) -> Void)?
    var onChunkTranscribedForTranslation: (@MainActor (_ chunkID: Int64) -> Void)?
    var currentSettingsLLM: LLMSettings { llmSettings }
    var currentStore: Store { store }
    var databaseStore: Store { store }
    private let callActiveBox = CallActiveBox()
    private let pendingPostCallSummary = PostCallFlag()
    private let autoSummaryAttempts = AutoSummaryAttemptTracker()
    private let log: @MainActor (EventKind, String) -> Void
    private var run: Task<Void, Never>?
    private var reloadWork: DispatchWorkItem?
    private var reloadGeneration: UInt64 = 0
    private var searchWork: DispatchWorkItem?
    private var searchGeneration: UInt64 = 0
    private var searchCancellables: Set<AnyCancellable> = []
    private var pendingJumpSegmentID: Int64?
    private var bannerDismissWork: DispatchWorkItem?
    private var autoSummaryDismissWork: DispatchWorkItem?
    private var callEndedSummaryWork: DispatchWorkItem?
    private var callEndedBackupSummaryWork: DispatchWorkItem?
    private var autoSummaryTimer: Timer?
    private var isCheckingAutoSummaries = false
    private var floatingTodoPanel: FloatingTodoPanelController?
    private var liveSnapshotWork: Task<Void, Never>?
    private let liveSnapshotQueue = DispatchQueue(label: "com.four.earpiece.live-snapshot", qos: .utility)
    private var liveCaptionDemandCount = 0
    private var isCallLiveActive = false
    private var isRecordingLive = false
    private var liveStopGraceWork: DispatchWorkItem?
    private var following: AnyCancellable?
    private var lastAutoTrackedToday: String
    private var dayChangeObservers: [NSObjectProtocol] = []
    private var externalStoreObserver: NSObjectProtocol?
    private var todoFileObserver: AnyCancellable?
    private var todoFileStamp: [TodoFileStamp?] = []
    private var pendingTodoWrites = 0
    private let locale = Locale(identifier: "zh-CN")

    var sentenceCountOnCurrentDay: Int {
        conversations.reduce(0) { $0 + $1.segments.count }
    }

    init(store: Store, settings: AppSettings, log: @escaping @MainActor (EventKind, String) -> Void) {
        self.store = store
        self.log = log
        self.diarizationSettings = settings.diarization
        self.llmSettings = settings.llm
        speechEngine = SpeechEngine(locale: locale)
        let queue = TranscriptionQueue(store: store, transcriber: speechEngine)
        self.queue = queue
        self.linker = SpeakerLinker(store: store, settings: settings.diarization.sensitivity.matcherSettings)
        let initialDay = DayTime.dayKey(for: Date())
        self.day = initialDay
        self.lastAutoTrackedToday = initialDay
        setASRBackend(settings.asrBackend)
        refreshSenseVoiceModelStatus()
        watchTodoFiles()
        reload()
        loadSpeakers()
        refreshVoiceprintModelStatus()
        refreshLLMReadiness()
        setPeerLanguageMode(settings.peerLanguageMode)
        for source in audioRouter.tracks {
            source.onUpdate = { [weak self, track = source.track] finalized, volatile in
                DispatchQueue.main.async { [weak self] in
                    self?.receive(track: track, finalized: finalized, volatile: volatile)
                }
            }
        }
        following = player.$nowPlaying.sink { [weak self] sentence in
            guard let self, self.nowPlayingID != sentence?.id else { return }
            self.nowPlayingID = sentence?.id
        }
        player.onChunkFinished = { [weak self] finishedChunkID, lastSegmentID in
            self?.advancePlaybackAfterChunk(finishedChunkID: finishedChunkID, lastSegmentID: lastSegmentID)
        }
        search.$query
            .dropFirst()
            .sink { [weak self] _ in self?.scheduleSearch(debounceMS: 220) }
            .store(in: &searchCancellables)
        search.$daysLimit
            .dropFirst()
            .sink { [weak self] _ in self?.scheduleSearch(debounceMS: 0) }
            .store(in: &searchCancellables)
        search.$speakerID
            .dropFirst()
            .sink { [weak self] _ in self?.scheduleSearch(debounceMS: 0) }
            .store(in: &searchCancellables)
        Task {
            await queue.setDeletesSilentAudio(settings.deleteSilentAudio)
            await queue.setEventHandler { [weak self] event in
                Task { @MainActor in self?.handle(event) }
            }
        }
    }

    /// Asks for speech recognition the first time, then looks for the speech model.
    func start() {
        registerQuickNoteHotkey()
        registerDayRolloverObservers()
        registerExternalStoreMutationObserver()
        startAutoSummarySettlementTimer()
        if isFloatingTodoVisible {
            showFloatingTodoPanel()
        }
        let store = store
        Task.detached(priority: .utility) { [weak self] in
            let folded = (try? store.reconcileAllOverlappingDays()) ?? 0
            await MainActor.run { [weak self] in
                if folded > 0 { self?.reload() }
                self?.syncAllTranscriptFiles()
            }
        }
        backfillVoiceprints()
        autoPrepareVoiceprintModelIfNeeded()
        startedASR = true
        refreshSenseVoiceModelStatus()
    }

    private func autoPrepareVoiceprintModelIfNeeded() {
        guard diarizationSettings.provider == .localModel,
              Bundle.main.bundleIdentifier == "com.four.earpiece",
              ProcessInfo.processInfo.environment["EARPIECE_DATA_DIR"] == nil else { return }
        Task.detached(priority: .utility) { [weak self] in
            guard !VoiceprintService.modelIsDownloaded else { return }
            await MainActor.run { [weak self] in
                guard let self, self.diarizationSettings.provider == .localModel else { return }
                self.downloadVoiceprintModel()
            }
        }
    }

    private func activateRecognition() {
        guard startedASR else { return }
        if readiness == .ready {
            refreshPending()
            kick()
            return
        }
        guard !checkingApple, appleReadiness == .checking else { return }
        checkingApple = true
        Task {
            defer { checkingApple = false }
            switch await SpeechEngine.authorization(request: true) {
            case "authorized":
                await checkModel()
            case "restricted":
                appleReadiness = .unavailable("这台 Mac 不允许使用语音识别（系统设了限制）")
            case "denied", "notDetermined":
                appleReadiness = .notAllowed
            default:
                appleReadiness = .unavailable("还没有允许 耳返 使用语音识别")
            }
        }
    }

    func checkModel() async {
        let status = await SpeechEngine.status(for: locale)
        if status.speechTranscriber.installed || status.dictationTranscriber.installed {
            appleReadiness = .ready
            refreshPending()
            kick()
        } else if (status.speechTranscriber.supported && status.speechTranscriber.needsDownload)
               || (status.dictationTranscriber.supported && status.dictationTranscriber.needsDownload) {
            appleReadiness = .missingModel
        } else if status.sfSpeechRecognizer.installed {
            appleReadiness = .ready
            refreshPending()
            kick()
        } else if status.speechTranscriber.supported || status.dictationTranscriber.supported || status.sfSpeechRecognizer.supported {
            appleReadiness = .missingModel
        } else {
            appleReadiness = .unavailable("这台 Mac 的语音识别不支持中文（zh-CN）")
        }
    }

    func installModel() {
        Task {
            appleReadiness = .installing(progress: 0)
            do {
                try await SpeechEngine.installAssets(for: locale) { fraction in
                    Task { @MainActor in
                        if case .installing = self.appleReadiness { self.appleReadiness = .installing(progress: fraction) }
                    }
                }
                log(.languagePack, "中文语音模型已下载")
                await checkModel()
            } catch {
                log(.languagePack, "语音模型下载失败：\(error.localizedDescription)")
                appleReadiness = .missingModel
            }
        }
    }

    private func setASRBackend(_ backend: LocalASRBackend) {
        asrBackend = backend
        speechEngine.setASRBackend(backend)
        for track in audioRouter.tracks { track.updateASRBackend(backend) }
    }

    func applySettings(_ settings: AppSettings) {
        if settings.asrBackend != asrBackend {
            setASRBackend(settings.asrBackend)
            activateRecognition()
        }
        setPeerLanguageMode(settings.peerLanguageMode)
        let oldDiarization = diarizationSettings
        let oldLLM = llmSettings
        diarizationSettings = settings.diarization
        llmSettings = settings.llm
        if oldLLM != settings.llm {
            autoSummaryAttempts.reset()
        }
        refreshLLMReadiness()
        let linker = linker
        Task {
            await queue.setDeletesSilentAudio(settings.deleteSilentAudio)
            await linker.updateSettings(settings.diarization.sensitivity.matcherSettings)
            if oldDiarization.sensitivity != settings.diarization.sensitivity,
               settings.diarization.provider == .localModel {
                _ = try? await linker.relinkAll()
                await MainActor.run {
                    self.reload()
                    self.syncAllTranscriptFiles()
                }
            }
        }
    }

    func refreshLLMReadiness() {
        let settings = llmSettings
        Task.detached(priority: .utility) { [weak self] in
            let apiKey = settings.requiresAPIKey ? KeychainSecret.load(account: LLMClient.keychainAccount) : nil
            let ready = settings.isReady(apiKey: apiKey)
            await MainActor.run { [weak self] in
                guard let self else { return }
                if self.isLLMReady != ready {
                    self.isLLMReady = ready
                }
            }
        }
    }

    /// Transcribes whatever is waiting, unless a run is already doing that.
    func kick() {
        guard readiness == .ready, run == nil else { return }
        run = Task {
            let hitFailureLimit = await queue.run()
            let waiting = await queue.untranscribedCount()
            let failedCount = (try? store.transcriptCounts()[.failed]) ?? 0
            run = nil
            pending = waiting
            if failed != failedCount { failed = failedCount }
            reload()
            if waiting > 0 && !hitFailureLimit {
                kick()
            }
        }
    }

    func retryFailed() {
        Task {
            await queue.retryFailed()
            refreshPending()
            kick()
        }
    }

    // MARK: - Days & Navigation

    var dayTitle: String {
        Self.displayTitle(for: day)
    }

    static func displayTitle(for dayKey: String) -> String {
        let today = DayTime.dayKey(for: Date())
        if dayKey == today {
            return "今天 · \(shortMonthDay(dayKey))"
        }
        if let ordinal = DayTime.dayOrdinal(dayKey), DayTime.day(fromOrdinal: ordinal + 1) == today {
            return "昨天 · \(shortMonthDay(dayKey))"
        }
        return shortMonthDay(dayKey)
    }

    static func shortDayLabel(for dayKey: String) -> String {
        let today = DayTime.dayKey(for: Date())
        if dayKey == today { return "今天" }
        if let ordinal = DayTime.dayOrdinal(dayKey), DayTime.day(fromOrdinal: ordinal + 1) == today { return "昨天" }
        return shortMonthDay(dayKey)
    }

    private static func shortMonthDay(_ dayKey: String) -> String {
        let parts = dayKey.split(separator: "-")
        guard parts.count == 3, let m = Int(parts[1]), let d = Int(parts[2]) else { return dayKey }
        return "\(m)月\(d)日"
    }

    var canGoForward: Bool { day != DayTime.dayKey(for: Date()) }

    func shiftDay(_ steps: Int) {
        guard let ordinal = DayTime.dayOrdinal(day), let target = DayTime.dayOrdinal(DayTime.dayKey(for: Date())),
              ordinal + steps <= target else { return }
        day = DayTime.day(fromOrdinal: ordinal + steps)
    }

    func reload() {
        reloadGeneration &+= 1
        let generation = reloadGeneration
        let targetDay = day
        let store = store
        let calendar = calendarContext
        let hasSelfVP = hasSelfVoiceprint
        let selfSpeakerID = speakers.first(where: { $0.isSelf })?.id
        let searchNeedsRefresh = !search.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        Task.detached(priority: .userInitiated) { [weak self] in
            let segments = (try? store.segments(onDay: targetDay)) ?? []
            let dayChunks = (try? store.chunks(onDay: targetDay)) ?? []
            let chunkDevices = Dictionary(uniqueKeysWithValues: dayChunks.map { ($0.id, $0.deviceName) })
            let dayNotes = (try? store.notes(onDay: targetDay)) ?? []
            // Browsing history must not change the vocabulary of today's recording.
            let today = DayTime.dayKey(for: Date())
            let currentNotes = targetDay == today ? dayNotes : (try? store.notes(onDay: today)) ?? []
            let noteTexts = currentNotes.map(\.text)
            let cachedSummaries = (try? store.conversationSummaries(onDay: targetDay)) ?? []
            let summariesMap = Dictionary(uniqueKeysWithValues: cachedSummaries.map { ($0.conversationStartMS, $0) })
            let calendarAuthorized = calendar.isAuthorized
            let dayMeetings = calendarAuthorized ? calendar.meetings(onDay: targetDay) : []
            let windows = Self.contextWindows(from: dayMeetings)
            let chunkOrigins = Dictionary(uniqueKeysWithValues: dayChunks.map { ($0.id, $0.origin) })
            let callEvents = (try? store.callDetectionTimestampsMS(onDay: targetDay, chunks: dayChunks)) ?? []
            let callChunkIDs = ConversationGrouper.inferCallChunkIDs(
                segments: segments,
                chunks: dayChunks,
                callEventTimesMS: callEvents
            )
            let convs = ConversationGrouper.group(
                segments,
                windows: windows,
                callChunkIDs: callChunkIDs,
                chunkOrigins: chunkOrigins,
                callEventTimesMS: callEvents
            )
            let items = Self.buildConversationItems(
                conversations: convs,
                chunkDevices: chunkDevices,
                callChunkIDs: callChunkIDs,
                dayNotes: dayNotes,
                dayMeetings: dayMeetings,
                summariesMap: summariesMap,
                hasSelfVoiceprint: hasSelfVP,
                selfSpeakerID: selfSpeakerID
            )
            let daySummaries = (try? store.daySummaries(limit: 60)) ?? []
            let recentSegments = (try? store.recentSegments(limit: 3)) ?? []
            let latestSummary = (try? store.recentConversationSummaries(limitDays: 14))?.first
            let todos = Self.buildTodos(store: store, limitDays: 30)

            await MainActor.run { [weak self] in
                guard let self, self.reloadGeneration == generation, self.day == targetDay else { return }
                self.dayCallChunkIDs = callChunkIDs
                if self.chunkDevices != chunkDevices { self.chunkDevices = chunkDevices }
                if self.dayNotes != dayNotes { self.dayNotes = dayNotes }
                self.updateQuickNotes(noteTexts)
                if self.daySummariesMap != summariesMap { self.daySummariesMap = summariesMap }
                if self.calendarAuthorized != calendarAuthorized {
                    self.todayCache = nil
                    self.calendarAuthorized = calendarAuthorized
                }
                if calendarAuthorized, targetDay == DayTime.dayKey(forMS: DayTime.nowMS()) {
                    self.todayCache = (targetDay, dayMeetings)
                }
                if self.dayMeetings != dayMeetings { self.dayMeetings = dayMeetings }
                if self.conversations != convs { self.conversations = convs }
                if self.conversationItems != items { self.conversationItems = items }
                if self.daySummaries != daySummaries { self.daySummaries = daySummaries }
                if self.recentSegments != recentSegments { self.recentSegments = recentSegments }
                if self.latestSummary != latestSummary { self.latestSummary = latestSummary }
                if self.todoState.todos != todos { self.todoState.todos = todos }

                if let pendingSegID = self.pendingJumpSegmentID,
                   let match = items.first(where: { $0.conversation.segments.contains(where: { $0.id == pendingSegID }) }) {
                    self.pendingJumpSegmentID = nil
                    self.requestedConversationStartMS = match.conversation.startMS
                }
                if searchNeedsRefresh {
                    self.runSearch()
                }
            }
        }
    }

    // MARK: - Unified Todo List & Floating Todo Panel

    nonisolated private static func buildConversationItems(
        conversations: [Conversation],
        chunkDevices: [Int64: String],
        callChunkIDs: Set<Int64>,
        dayNotes: [NoteRecord],
        dayMeetings: [CalendarMeeting],
        summariesMap: [Int64: ConversationSummaryRecord],
        hasSelfVoiceprint: Bool,
        selfSpeakerID: String?
    ) -> [ConversationItemMeta] {
        conversations.reversed().map { conversation in
            let meeting = CalendarContext.match(conversation: conversation, in: dayMeetings)
            let badge = conversation.segments.contains { $0.mergedSourceTiers.count > 1 }
                ? SourceBadgeInfo(symbol: "waveform.badge.plus", label: "录音已合并", help: "已按时间去除重叠录音中的重复内容")
                : nil
            let notes = dayNotes.filter { $0.conversationStartMS == conversation.startMS }
            let summary = summariesMap[conversation.startMS]
            let isDualTrackCall = conversation.isDualTrackCall || conversation.segments.contains { seg in
                guard let dev = chunkDevices[seg.chunkID] else { return false }
                return dev.contains("系统")
            }
            let isLocalCallOrMeeting = isDualTrackCall || conversation.segments.contains {
                callChunkIDs.contains($0.chunkID)
            }
            let isBystander: Bool = {
                guard hasSelfVoiceprint,
                      conversation.segments.count >= 4,
                      meeting == nil,
                      !isLocalCallOrMeeting else { return false }
                let userSpoke = conversation.segments.contains { seg in
                    if let selfSpeakerID, seg.speakerID == selfSpeakerID { return true }
                    return seg.displaySpeaker == "我"
                }
                return !userSpoke
            }()
            let isNoise = conversation.isNoiseSnippet(
                hasSummary: summary != nil,
                hasMeeting: meeting != nil,
                hasNotes: !notes.isEmpty,
                isAmbientBystander: isBystander,
                isLocalCallOrMeeting: isLocalCallOrMeeting
            )
            let startClock = String(DayTime.clockString(forMS: conversation.startMS).prefix(5))
            let title: String
            if let summaryTitle = summary?.title.trimmingCharacters(in: .whitespacesAndNewlines), !summaryTitle.isEmpty {
                title = summaryTitle
            } else if let meetingTitle = meeting?.title.trimmingCharacters(in: .whitespacesAndNewlines), !meetingTitle.isEmpty {
                title = meetingTitle
            } else if isDualTrackCall {
                title = "双轨通话 · \(startClock)"
            } else if isLocalCallOrMeeting {
                title = "通话会议 · \(startClock)"
            } else if let firstText = conversation.segments.first?.displayText.trimmingCharacters(in: .whitespacesAndNewlines),
                      !firstText.isEmpty {
                title = firstText.count > 22 ? String(firstText.prefix(22)) + "…" : firstText
            } else {
                title = "对话记录 · \(startClock)"
            }

            let preview: String
            if let summaryBody = summary?.plainPreviewText, !summaryBody.isEmpty {
                preview = summaryBody
            } else {
                let joined = conversation.segments.prefix(3)
                    .map { seg -> String in
                        let text = seg.displayText.trimmingCharacters(in: .whitespacesAndNewlines)
                        if let speaker = seg.displaySpeaker, !speaker.isEmpty {
                            return "\(speaker)：\(text)"
                        }
                        return text
                    }
                    .joined(separator: " ")
                preview = joined.count > 90 ? String(joined.prefix(90)) + "…" : joined
            }

            return ConversationItemMeta(
                conversation: conversation,
                meeting: meeting,
                sourceBadge: badge,
                notes: notes,
                summary: summary,
                isAmbientBystander: isBystander,
                isDualTrackCall: isDualTrackCall,
                isNoiseSnippet: isNoise,
                displayTitle: title,
                previewText: preview
            )
        }
    }

    nonisolated private static func buildTodos(store: Store, limitDays: Int = 30) -> [TodoEntry] {
        var collected: [TodoEntry] = []
        let summaries = (try? store.recentConversationSummaries(limitDays: limitDays)) ?? []
        for summary in summaries {
            for item in summary.actionItems {
                collected.append(TodoEntry(
                    id: "ai-\(summary.day)-\(summary.conversationStartMS)-\(item.id)",
                    task: item.task,
                    owner: item.owner,
                    day: summary.day,
                    timeMS: item.timeMS ?? summary.conversationStartMS,
                    conversationStartMS: summary.conversationStartMS,
                    segmentID: item.segmentID,
                    sourceTitle: summary.title,
                    isDone: item.isDone,
                    origin: .ai(day: summary.day, conversationStartMS: summary.conversationStartMS, actionItemID: item.id)
                ))
            }
        }
        let manual = (try? store.manualTodos()) ?? []
        for item in manual {
            collected.append(TodoEntry(
                id: "manual-\(item.id)",
                task: item.task,
                owner: item.owner,
                day: item.day,
                timeMS: item.createdMS,
                conversationStartMS: item.conversationStartMS,
                segmentID: nil,
                sourceTitle: item.sourceTitle,
                isDone: item.isDone,
                origin: .manual(id: item.id)
            ))
        }
        collected.sort { lhs, rhs in
            if lhs.isDone != rhs.isDone { return !lhs.isDone }
            return lhs.timeMS > rhs.timeMS
        }
        return collected
    }

    func reloadTodos(limitDays: Int = 30) {
        let store = store
        Task.detached(priority: .userInitiated) { [weak self] in
            let collected = Self.buildTodos(store: store, limitDays: limitDays)
            await MainActor.run { [weak self] in
                guard let self else { return }
                if self.todoState.todos != collected {
                    self.todoState.todos = collected
                }
            }
        }
    }

    private func refreshDaySummariesAndTodosAsync(affectingDay itemDay: String) {
        let store = store
        let currentDay = day
        Task.detached(priority: .userInitiated) { [weak self] in
            let collected = Self.buildTodos(store: store, limitDays: 30)
            let daySummariesList: [ConversationSummaryRecord]? = (itemDay == currentDay)
                ? ((try? store.conversationSummaries(onDay: currentDay)) ?? [])
                : nil
            let latest = (try? store.recentConversationSummaries(limitDays: 14))?.first
            await MainActor.run { [weak self] in
                guard let self else { return }
                if self.todoState.todos != collected {
                    self.todoState.todos = collected
                }
                if self.latestSummary != latest {
                    self.latestSummary = latest
                }
                if let list = daySummariesList, currentDay == self.day {
                    let map = Dictionary(uniqueKeysWithValues: list.map { ($0.conversationStartMS, $0) })
                    self.daySummariesMap = map
                    self.conversationItems = Self.buildConversationItems(
                        conversations: self.conversations,
                        chunkDevices: self.chunkDevices,
                        callChunkIDs: self.dayCallChunkIDs,
                        dayNotes: self.dayNotes,
                        dayMeetings: self.dayMeetings,
                        summariesMap: map,
                        hasSelfVoiceprint: self.hasSelfVoiceprint,
                        selfSpeakerID: self.speakers.first(where: { $0.isSelf })?.id
                    )
                }
            }
        }
    }

    private func writeTodo(affectingDay day: String? = nil, _ change: @escaping @Sendable (Store) throws -> Void) {
        if pendingTodoWrites == 0 { todoState.writeError = nil }
        pendingTodoWrites += 1
        let store = store
        Task.detached(priority: .userInitiated) { [weak self] in
            let result = Result { try change(store) }
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.finishTodoWrite()
                if case .failure(let error) = result {
                    self.log(.error, "待办未保存：\(error.localizedDescription)")
                    self.todoState.writeError = "待办未保存，请重试。"
                }
                if let day {
                    self.refreshDaySummariesAndTodosAsync(affectingDay: day)
                } else {
                    self.reloadTodos()
                }
            }
        }
    }

    func toggleTodo(_ entry: TodoEntry) {
        switch entry.origin {
        case .ai(let day, let start, let id):
            writeTodo(affectingDay: day) { store in
                _ = try store.setActionItemDone(day: day, conversationStartMS: start,
                                                actionItemID: id, isDone: !entry.isDone)
            }
        case .manual(let id):
            writeTodo { store in
                try store.updateManualTodos { list in
                    if let index = list.firstIndex(where: { $0.id == id }) {
                        list[index].isDone.toggle()
                    }
                }
            }
        }
    }

    func toggleActionItem(in summary: ConversationSummaryRecord, item: ActionItem) {
        writeTodo(affectingDay: summary.day) { store in
            _ = try store.setActionItemDone(day: summary.day, conversationStartMS: summary.conversationStartMS,
                                            actionItemID: item.id, isDone: !item.isDone)
        }
    }

    func addManualTodo(_ task: String, owner: String = "我") {
        let trimmed = task.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        writeTodo { store in
            try store.updateManualTodos { list in
                list.insert(ManualTodoRecord(task: trimmed, owner: owner), at: 0)
            }
        }
    }

    func deleteTodo(_ entry: TodoEntry) {
        switch entry.origin {
        case .ai(let day, let start, let id):
            writeTodo(affectingDay: day) { store in
                _ = try store.deleteActionItem(day: day, conversationStartMS: start, actionItemID: id)
            }
        case .manual(let id):
            writeTodo { store in
                try store.updateManualTodos { $0.removeAll { $0.id == id } }
            }
        }
    }

    func playTodoAudio(_ entry: TodoEntry) {
        let daySegs = (try? store.segments(onDay: entry.day)) ?? []
        if let segID = entry.segmentID, let exact = daySegs.first(where: { $0.id == segID }) {
            play(exact)
            return
        }
        if let nearest = daySegs.min(by: { abs($0.startMS - entry.timeMS) < abs($1.startMS - entry.timeMS) }) {
            play(nearest)
        }
    }

    func summary(for entry: TodoEntry) -> ConversationSummaryRecord? {
        let itemDay: String
        let convStartMS: Int64
        switch entry.origin {
        case .ai(let d, let startMS, _):
            itemDay = d
            convStartMS = startMS
        case .manual:
            guard let startMS = entry.conversationStartMS else { return nil }
            itemDay = entry.day
            convStartMS = startMS
        }
        if itemDay == day, let cached = daySummariesMap[convStartMS] {
            return cached
        }
        return (try? store.conversationSummaries(onDay: itemDay))?.first {
            $0.conversationStartMS == convStartMS
        }
    }

    @discardableResult
    func copyOpenTodosMarkdown() -> String {
        let open = todos.filter { !$0.isDone }
        let lines = open.map { item -> String in
            let clock = DayTime.clockString(forMS: item.timeMS)
            let owner = item.owner.isEmpty ? "" : "[\(item.owner)] "
            let source = item.sourceTitle.map { "（\($0) · \(clock)）" } ?? ""
            return "- [ ] \(owner)\(item.task)\(source)"
        }
        let text = lines.isEmpty ? "暂无未完成待办" : lines.joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        return text
    }

    func setFloatingTodoVisible(_ visible: Bool) {
        isFloatingTodoVisible = visible
        UserDefaults.standard.set(visible, forKey: "aear.floatingTodoVisible")
        if visible {
            showFloatingTodoPanel()
        } else {
            floatingTodoPanel?.hide()
        }
    }

    func setFloatingTodoPinned(_ pinned: Bool) {
        isFloatingTodoPinned = pinned
        UserDefaults.standard.set(pinned, forKey: "aear.floatingTodoPinned")
        floatingTodoPanel?.updateMode(pinned: pinned)
    }

    /// Shows the floating Todo overlay in pinned mode purely in memory without modifying `UserDefaults`.
    func showFloatingTodoPreview() {
        isFloatingTodoVisible = true
        isFloatingTodoPinned = true
        if floatingTodoPanel == nil {
            floatingTodoPanel = FloatingTodoPanelController(transcript: self)
        }
        floatingTodoPanel?.show(pinned: true)
    }

    private func showFloatingTodoPanel() {
        if floatingTodoPanel == nil {
            floatingTodoPanel = FloatingTodoPanelController(transcript: self)
        }
        floatingTodoPanel?.show(pinned: isFloatingTodoPinned)
    }

    func openQuickNote() {
        if quickNotePanel == nil {
            quickNotePanel = QuickNotePanelController { [weak self] text in
                self?.addNote(text)
            }
        }
        quickNotePanel?.show()
    }

    func addNote(_ text: String, conversationStartMS: Int64? = nil) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let targetDay = conversationStartMS.map { DayTime.dayKey(forMS: $0) } ?? DayTime.dayKey(for: Date())
        var record = NoteRecord(
            createdMS: DayTime.nowMS(),
            day: targetDay,
            text: trimmed,
            conversationStartMS: conversationStartMS
        )
        try? store.insertNote(&record)
        reload()
    }

    func deleteNote(_ note: NoteRecord) {
        try? store.deleteNote(id: note.id)
        reload()
    }

    func notes(for conversation: Conversation) -> [NoteRecord] {
        dayNotes.filter { $0.conversationStartMS == conversation.startMS }
    }

    var standaloneNotes: [NoteRecord] {
        let convStarts = Set(conversations.map(\.startMS))
        return dayNotes.filter { note in
            guard let anchor = note.conversationStartMS else { return true }
            return !convStarts.contains(anchor)
        }
    }

    private func registerQuickNoteHotkey() {
        let hk = GlobalHotkey(binding: .quickNote)
        if hk.register(action: { [weak self] in
            Task { @MainActor [weak self] in
                self?.openQuickNote()
            }
        }) {
            quickNoteHotkey = hk
        }
    }

    func requestCalendarAccess() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let granted = await self.calendarContext.requestAccess()
            self.todayCache = nil
            self.calendarAuthorized = granted
            if granted {
                self.dayMeetings = self.calendarContext.meetings(onDay: self.day)
            }
        }
    }

    func todayCalendarMeetings() -> [CalendarMeeting] {
        guard calendarContext.isAuthorized else {
            todayCache = nil
            return []
        }
        let today = DayTime.dayKey(forMS: DayTime.nowMS())
        if let todayCache, todayCache.day == today { return todayCache.meetings }
        let meetings = calendarContext.meetings(onDay: today)
        todayCache = (today, meetings)
        return meetings
    }

    func calendarMeeting(for conversation: Conversation) -> CalendarMeeting? {
        CalendarContext.match(conversation: conversation, in: dayMeetings)
    }

    func ensureSpeaker(named name: String) -> SpeakerRecord {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let existing = speakers.first(where: { $0.name.caseInsensitiveCompare(clean) == .orderedSame }) {
            return existing
        }
        return addSpeaker(name: clean) ?? ensureSelfSpeaker()
    }

    // MARK: - Playback

    /// Plays the recording from where this sentence starts.
    func play(_ segment: SegmentRecord, onlyThis: Bool = false) {
        playbackProblem = nil
        do {
            guard let chunk = try store.chunk(id: segment.chunkID) else {
                playbackProblem = "找不到这句话所在的录音"
                return
            }
            guard chunk.audioState == .kept, FileManager.default.fileExists(atPath: chunk.filePath) else {
                playbackProblem = chunk.audioState == .expired ? "这段录音已按保留期清理，只剩下文字" : "这段录音的文件不在了"
                return
            }
            try player.play(chunk: chunk, sentences: try store.segments(chunkID: chunk.id, includeMerged: false), from: segment, onlyThis: onlyThis)
        } catch {
            playbackProblem = "播放失败：\(error.localizedDescription)"
        }
    }

    /// Seamlessly continues playback into the next kept chunk within the same conversation
    /// when a 5-minute audio chunk finishes naturally.
    private func advancePlaybackAfterChunk(finishedChunkID: Int64, lastSegmentID: Int64?) {
        let conversation = conversations.first { conv in
            if let lastSegmentID, conv.segments.contains(where: { $0.id == lastSegmentID }) {
                return true
            }
            return conv.segments.contains(where: { $0.chunkID == finishedChunkID })
        }
        guard let conversation else { return }

        let anchorIndex: Int? = {
            if let idx = conversation.segments.lastIndex(where: { $0.chunkID == finishedChunkID }) {
                return idx
            }
            if let lastSegmentID {
                return conversation.segments.firstIndex(where: { $0.id == lastSegmentID })
            }
            return nil
        }()
        guard let idx = anchorIndex, idx + 1 < conversation.segments.count else { return }

        var checkedChunks: Set<Int64> = [finishedChunkID]
        for candidate in conversation.segments[(idx + 1)...] {
            guard !checkedChunks.contains(candidate.chunkID) else { continue }
            checkedChunks.insert(candidate.chunkID)
            if let chunk = try? store.chunk(id: candidate.chunkID),
               chunk.audioState == .kept,
               FileManager.default.fileExists(atPath: chunk.filePath) {
                play(candidate, onlyThis: false)
                return
            }
        }
    }

    func jumpToAndPlay(_ segment: SegmentRecord) {
        jumpToConversation(day: segment.day, conversationStartMS: nil, playSegment: segment)
    }

    func jumpToConversation(day targetDay: String, conversationStartMS: Int64?, playSegment: SegmentRecord? = nil) {
        if let conversationStartMS {
            pendingJumpSegmentID = nil
            requestedConversationStartMS = conversationStartMS
        } else if let playSegment {
            if targetDay == day,
               let match = conversationItems.first(where: { $0.conversation.segments.contains(where: { $0.id == playSegment.id }) }) {
                pendingJumpSegmentID = nil
                requestedConversationStartMS = match.conversation.startMS
            } else {
                pendingJumpSegmentID = playSegment.id
            }
        }
        if day != targetDay {
            day = targetDay
        }
        if let playSegment {
            play(playSegment)
        }
    }

    // MARK: - Search & Copy

    func scheduleSearch(debounceMS: Int = 220) {
        searchWork?.cancel()
        let trimmed = search.query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            searchGeneration &+= 1
            search.hits = []
            search.results = []
            search.isSearching = false
            return
        }
        if debounceMS <= 0 {
            runSearch()
            return
        }
        let work = DispatchWorkItem { [weak self] in
            self?.runSearch()
        }
        searchWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(debounceMS), execute: work)
    }

    func runSearch() {
        searchWork?.cancel()
        searchWork = nil
        let trimmed = search.query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            searchGeneration &+= 1
            search.hits = []
            search.results = []
            search.isSearching = false
            return
        }
        searchGeneration &+= 1
        let generation = searchGeneration
        let daysLimit = search.daysLimit
        let speakerID = search.speakerID
        let store = store
        search.isSearching = true

        Task.detached(priority: .userInitiated) { [weak self] in
            var sinceDay: String?
            if daysLimit > 0, let todayOrdinal = DayTime.dayOrdinal(DayTime.dayKey(for: Date())) {
                sinceDay = DayTime.day(fromOrdinal: todayOrdinal - daysLimit)
            }
            let foundHits = (try? store.searchAll(
                query: trimmed,
                sinceDay: sinceDay,
                speakerID: speakerID,
                limit: 120
            )) ?? []
            let foundSegments = foundHits.compactMap(\.segment)
            await MainActor.run { [weak self] in
                guard let self, self.searchGeneration == generation else { return }
                self.search.hits = foundHits
                self.search.results = foundSegments
                self.search.isSearching = false
            }
        }
    }

    func formatConversation(_ conversation: Conversation) -> String {
        TranscriptTurnGrouper.groupSegments(conversation.segments)
            .map { Self.formatTurn($0) }
            .joined(separator: "\n")
    }

    static func formatTurn(_ turn: TranscriptSpeakerTurn) -> String {
        let time = DayTime.clockString(forMS: turn.startMS)
        let body = turn.joinedDisplayText
        if let speaker = turn.displaySpeaker {
            return "[\(time)] \(speaker)：\(body)"
        }
        return "[\(time)] \(body)"
    }

    static func formatSummaryText(
        title: String,
        day: String,
        startMS: Int64,
        endMS: Int64,
        summary: ConversationSummaryRecord,
        notes: [NoteRecord] = []
    ) -> String {
        let startClock = String(DayTime.clockString(forMS: startMS).prefix(5))
        let endClock = String(DayTime.clockString(forMS: endMS).prefix(5))
        if summary.hasStructuredMarkdown {
            var sections: [String] = []
            sections.append("# \(title)（\(day) \(startClock)–\(endClock)）")
            let body = summary.renderedMarkdown
            if !body.isEmpty {
                sections.append(body)
            }
            if !summary.actionItems.isEmpty {
                let todoLines = summary.actionItems.map { item -> String in
                    let mark = item.isDone ? "x" : " "
                    return "- [\(mark)] \(item.task)"
                }.joined(separator: "\n")
                sections.append("## 待办\n\(todoLines)")
            }
            if !notes.isEmpty {
                let noteLines = notes.map { "- \($0.text)" }.joined(separator: "\n")
                sections.append("## 我的速记\n\(noteLines)")
            }
            return sections.joined(separator: "\n\n")
        }

        var sections: [String] = []
        sections.append("📋 \(title)（\(day) \(startClock)–\(endClock)）")

        let cleanSummary = summary.summary.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanSummary.isEmpty {
            sections.append("【核心结论】\n\(cleanSummary)")
        }
        if !summary.keyPoints.isEmpty {
            let bullets = summary.keyPoints.map { "• \($0)" }.joined(separator: "\n")
            sections.append("【讨论要点】\n\(bullets)")
        }
        if !summary.actionItems.isEmpty {
            let todoLines = summary.actionItems.map { item -> String in
                let mark = item.isDone ? "x" : " "
                let owner = (item.owner.isEmpty || item.owner == "待定") ? "" : "[\(item.owner)] "
                return "- [\(mark)] \(owner)\(item.task)"
            }.joined(separator: "\n")
            sections.append("【待办事项】\n\(todoLines)")
        }
        if !notes.isEmpty {
            let noteLines = notes.map { "• \($0.text)" }.joined(separator: "\n")
            sections.append("【我的速记】\n\(noteLines)")
        }
        return sections.joined(separator: "\n\n")
    }

    func formatFullConversationMarkdown(_ meta: ConversationItemMeta) -> String {
        let dayKey = meta.conversation.segments.first?.day ?? day
        let startClock = String(DayTime.clockString(forMS: meta.conversation.startMS).prefix(5))
        let endClock = String(DayTime.clockString(forMS: meta.conversation.endMS).prefix(5))
        var blocks: [String] = []
        if let summary = meta.summary {
            blocks.append(Self.formatSummaryText(
                title: meta.displayTitle,
                day: dayKey,
                startMS: meta.conversation.startMS,
                endMS: meta.conversation.endMS,
                summary: summary,
                notes: meta.notes
            ))
        } else {
            blocks.append("# \(meta.displayTitle)（\(dayKey) \(startClock)–\(endClock)）")
            if !meta.notes.isEmpty {
                let noteLines = meta.notes.map { "- \($0.text)" }.joined(separator: "\n")
                blocks.append("## 我的速记\n\(noteLines)")
            }
        }
        blocks.append("## 原话逐字稿\n\(formatConversation(meta.conversation))")
        return blocks.joined(separator: "\n\n")
    }

    static func formatSegment(_ segment: SegmentRecord) -> String {
        let time = DayTime.clockString(forMS: segment.startMS)
        if let speaker = segment.displaySpeaker {
            return "[\(time)] \(speaker)：\(segment.displayText)"
        }
        return "[\(time)] \(segment.displayText)"
    }

    func setPeerLanguageMode(_ mode: PeerLanguageMode) {
        let locale = Locale(identifier: mode.preferredASRIdentifier)
        audioRouter.peerLiveTranscriber.updateLocale(locale)
        speechEngine.setPeerLocale(mode == .english ? locale : nil)
    }

    private func receive(track: LiveUtterance.SpeakerTrack, finalized: [LiveUtterance], volatile: LiveUtterance?) {
        guard isRecordingLive else { return }
        let previous = Dictionary((trackLines[track] ?? []).map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        trackLines[track] = (finalized + (volatile.map { [$0] } ?? [])).map { line in
            var result = line
            if let saved = previous[line.id] {
                result.translatedText = saved.translatedText ?? line.translatedText
                result.speakerName = saved.speakerName ?? line.speakerName
                result.speakerOrigin = saved.speakerOrigin ?? line.speakerOrigin
            }
            return result
        }
        publishLines()
        onLiveTurnUpdate?(live.finalized, live.volatile)
        scheduleLiveSnapshot()
    }

    private func publishLines() {
        let peerLines = trackLines[.peer] ?? []
        let filteredMe: [LiveUtterance]
        if let meLines = trackLines[.me], !peerLines.isEmpty {
            filteredMe = SpeechEngine.filterLiveDualTrackEcho(me: meLines, peer: peerLines)
        } else {
            filteredMe = trackLines[.me] ?? []
        }
        let mixedLines = trackLines[.mixed] ?? []
        let lines = (mixedLines + filteredMe + peerLines).sorted {
            ($0.startMS, $0.track.rawValue) < ($1.startMS, $1.track.rawValue)
        }
        live.update(finalized: lines.filter(\.isFinal), drafts: lines.filter { !$0.isFinal })
    }

    func updateLiveTranslation(utteranceID: UUID, translatedText: String) {
        updateLiveUtterance(utteranceID) { $0.translatedText = translatedText.isEmpty ? nil : translatedText }
    }

    func updateLiveSpeaker(utteranceID: UUID, name: String, origin: LiveParticipantSource) {
        updateLiveUtterance(utteranceID) {
            $0.speakerName = name
            $0.speakerOrigin = origin
        }
    }

    private func updateLiveUtterance(_ utteranceID: UUID, change: (inout LiveUtterance) -> Void) {
        for track in Array(trackLines.keys) {
            guard let index = trackLines[track]?.firstIndex(where: { $0.id == utteranceID }) else { continue }
            change(&trackLines[track, default: []][index])
            publishLines()
            scheduleLiveSnapshot()
            return
        }
    }

    private var translationExports: [String: Task<Void, Never>] = [:]

    func persistSegmentTranslation(segmentID: Int64, translatedText: String) {
        let segmentDay = recentSegments.first { $0.id == segmentID }?.day ?? day
        persistSegmentTranslation(segmentID: segmentID, translatedText: translatedText, day: segmentDay)
    }

    func persistSegmentTranslation(segmentID: Int64, translatedText: String, day dayKey: String) {
        do {
            try store.updateSegmentTranslation(segmentID: segmentID, translatedText: translatedText)
            // The last translation can arrive after the queue's final export. A
            // different day's translations must not cancel this day's pending write.
            translationExports[dayKey]?.cancel()
            translationExports[dayKey] = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                self.translationExports[dayKey] = nil
                self.syncDayTranscriptFile(dayKey)
            }
            guard recentSegments.contains(where: { $0.id == segmentID }) ||
                conversationItems.contains(where: { $0.conversation.segments.contains { $0.id == segmentID } }) else { return }
            scheduleReload()
        } catch {
            log(.error, "译文保存失败：\(error.localizedDescription)")
        }
    }

    nonisolated func feedDualLivePCM(mic: AVAudioPCMBuffer, system: AVAudioPCMBuffer?, systemActive: Bool) {
        audioRouter.feed(mic, system: system, active: systemActive)
    }

    private var shouldRunLiveTranscriber: Bool {
        isRecordingLive && (liveCaptionDemandCount > 0 || isCallLiveActive)
    }

    func beginLiveCaptionDemand() {
        liveCaptionDemandCount += 1
        reconcileLiveTranscriber()
    }

    func endLiveCaptionDemand() {
        liveCaptionDemandCount = max(0, liveCaptionDemandCount - 1)
        reconcileLiveTranscriber()
    }

    func setCallLiveCaptionActive(_ active: Bool) {
        if active {
            pendingPostCallSummary.set(false)
            callEndedSummaryWork?.cancel()
            callEndedBackupSummaryWork?.cancel()
        }
        guard isCallLiveActive != active else { return }
        isCallLiveActive = active
        reconcileLiveTranscriber()
    }

    private func reconcileLiveTranscriber() {
        if shouldRunLiveTranscriber {
            liveStopGraceWork?.cancel()
            liveStopGraceWork = nil
            audioRouter.start(DayTime.nowMS())
        } else if liveStopGraceWork == nil {
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.liveStopGraceWork = nil
                if !self.shouldRunLiveTranscriber {
                    self.audioRouter.stop()
                }
            }
            liveStopGraceWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: work)
        }
    }

    /// Starts a fresh live streaming session anchored at a chunk's wall-clock start time.
    nonisolated func startLiveSession(anchorMS: Int64) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.isRecordingLive = true
            self.liveStopGraceWork?.cancel()
            self.liveStopGraceWork = nil
            if self.shouldRunLiveTranscriber {
                self.audioRouter.start(anchorMS, newChunk: true)
            } else {
                self.audioRouter.stop()
            }
        }
    }

    /// Feeds converted 16 kHz mono Float32 PCM straight to the live transcriber (off MainActor).
    nonisolated func feedLivePCM(_ buffer: AVAudioPCMBuffer) {
        audioRouter.feed(buffer, system: nil, active: false, legacy: true)
    }

    /// Stops live transcription when recording pauses or stops.
    func stopLiveSession() {
        isRecordingLive = false
        liveStopGraceWork?.cancel()
        liveStopGraceWork = nil
        audioRouter.stop()
        trackLines.removeAll()
        publishLines()
        onLiveTurnUpdate?([], nil)
        liveSnapshotWork?.cancel()
        liveSnapshotWork = nil
        writeLiveSnapshot()
    }

    private struct TodoFileStamp: Equatable {
        let modified: Date
        let size: UInt64

        init?(_ path: String) {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
                  let date = attributes[.modificationDate] as? Date,
                  let bytes = attributes[.size] as? UInt64 else { return nil }
            modified = date
            size = bytes
        }
    }

    private func todoFiles() -> [TodoFileStamp?] {
        let path = store.url.path
        return [TodoFileStamp(path), TodoFileStamp(path + "-wal")]
    }

    private func watchTodoFiles() {
        todoFileStamp = todoFiles()
        todoFileObserver = Timer.publish(every: 0.75, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                guard let self, self.pendingTodoWrites == 0 else { return }
                let stamp = self.todoFiles()
                guard stamp != self.todoFileStamp else { return }
                self.todoFileStamp = stamp
                // WAL changes can also be unrelated to todos. Only publish a changed list.
                self.reloadTodos()
            }
    }

    private func finishTodoWrite() {
        pendingTodoWrites -= 1
        // The local refresh that follows also reads any concurrent external writes.
        if pendingTodoWrites == 0 { todoFileStamp = todoFiles() }
    }

    private func registerExternalStoreMutationObserver() {
        guard externalStoreObserver == nil else { return }
        externalStoreObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(StorageLayout.storeDidMutateNotificationName),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.reload()
            }
        }
    }

    private func scheduleLiveSnapshot() {
        // Read the latest lines when the timer fires. Continuous deltas must not
        // postpone the write indefinitely, and a late annotation needs its own tick.
        guard liveSnapshotWork == nil else { return }
        liveSnapshotWork = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.liveSnapshotWork = nil
            self.writeLiveSnapshot()
        }
    }

    private func writeLiveSnapshot() {
        let items = liveUtterances
        let url = StorageLayout.liveTranscriptURL
        // Serialise writes and removal so a slow write can't revive a stopped session.
        liveSnapshotQueue.async {
            guard !items.isEmpty else {
                try? FileManager.default.removeItem(at: url)
                return
            }
            let payload: [String: Any] = [
                "updatedAtMS": DayTime.nowMS(),
                "day": DayTime.dayKey(for: Date()),
                "utterances": items.map { item -> [String: Any] in
                    var dict: [String: Any] = [
                        "startMS": item.startMS,
                        "text": item.text,
                        "isFinal": item.isFinal,
                        "track": item.track == .me ? "me" : (item.track == .peer ? "peer" : "mixed"),
                    ]
                    if let name = item.speakerName, !name.isEmpty {
                        dict["speakerName"] = name
                    }
                    if let zh = item.translatedText, !zh.isEmpty {
                        dict["translatedText"] = zh
                    }
                    return dict
                },
            ]
            if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    /// Copies the last `minutes` of transcribed sentences (including live text) to the pasteboard.
    @discardableResult
    func copyRecent(minutes: Int = 5) -> Int {
        let cutoff = DayTime.nowMS() - Int64(minutes) * 60_000
        let segments = (try? store.segments(sinceMS: cutoff)) ?? []
        var lines = segments.map { Self.formatSegment($0) }
        let lastSavedMS = segments.last?.endMS ?? 0
        for live in liveUtterances where live.startMS >= max(cutoff, lastSavedMS) {
            lines.append("[\(DayTime.clockString(forMS: live.startMS))] \(live.text)")
        }
        if lines.isEmpty {
            let fallback = (try? store.recentSegments(limit: 10)) ?? []
            lines = fallback.map { Self.formatSegment($0) }
        }
        guard !lines.isEmpty else { return 0 }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
        return lines.count
    }

    // MARK: - Built-in LLM (Overlap Fusion, Polishing & Summaries)

    var isLLMConfigured: Bool {
        isLLMReady
    }

    func testLLMConnection(settings: LLMSettings, apiKey: String) {
        guard !isTestingLLM else { return }
        isTestingLLM = true
        llmTestResult = nil
        Task {
            do {
                let message = try await LLMClient.testConnection(settings: settings, apiKey: apiKey)
                llmTestResult = (true, message)
            } catch {
                llmTestResult = (false, error.localizedDescription)
            }
            isTestingLLM = false
        }
    }

    func refineConversation(_ conversation: Conversation) {
        guard !refiningConversationIDs.contains(conversation.startMS) else { return }
        guard llmSettings.enabled else {
            aiActionError = "请先在「设置 → AI 与声纹」启用并配置模型或 API Key"
            return
        }
        aiActionError = nil
        refiningConversationIDs.insert(conversation.startMS)

        let store = store
        let settings = llmSettings
        let provider = diarizationSettings.provider
        let convStartMS = conversation.startMS
        let segments = conversation.segments
        let dayKey = segments.first?.day ?? day

        Task.detached(priority: .utility) { [weak self] in
            let apiKey = settings.requiresAPIKey ? KeychainSecret.load(account: LLMClient.keychainAccount) : nil
            guard settings.isReady(apiKey: apiKey) else {
                await MainActor.run { [weak self] in
                    self?.refiningConversationIDs.remove(convStartMS)
                    self?.isLLMReady = false
                    self?.aiActionError = "请先在「设置 → AI 与声纹」启用并配置模型或 API Key"
                }
                return
            }
            var actionError: String?
            do {
                let chunks = (try? store.chunks(onDay: dayKey)) ?? []
                let deviceMap = Dictionary(uniqueKeysWithValues: chunks.map { ($0.id, $0.deviceName) })
                let candidates = Self.buildOverlapCandidates(for: segments, store: store, chunkDevices: deviceMap)
                let updates = try await LLMClient.refineSegments(candidates, settings: settings, apiKey: apiKey)
                let updateMap = Dictionary(uniqueKeysWithValues: updates.map { ($0.segmentID, $0.refinedText) })
                let existingMap = Dictionary(uniqueKeysWithValues: segments.map { ($0.id, $0) })

                try store.transaction {
                    for cand in candidates {
                        if let refined = updateMap[cand.segmentID] {
                            try store.updateSegmentRefinement(segmentID: cand.segmentID, refinedText: refined, model: settings.model)
                        } else {
                            let preserved = existingMap[cand.segmentID]?.refinedText
                            try store.updateSegmentRefinement(segmentID: cand.segmentID, refinedText: preserved, model: settings.model)
                        }
                    }
                }
                _ = try? DayExporter.syncDay(dayKey, from: store, speakerDiarization: provider)
            } catch {
                actionError = error.localizedDescription
            }

            await MainActor.run { [weak self] in
                guard let self else { return }
                self.refiningConversationIDs.remove(convStartMS)
                if let actionError {
                    self.aiActionError = "AI 融合纠错失败：\(actionError)"
                }
                self.reload()
            }
        }
    }

    func summarizeConversation(_ conversation: Conversation) {
        guard !summarizingConversationIDs.contains(conversation.startMS) else { return }
        guard llmSettings.enabled else {
            aiActionError = "请先在「设置 → AI 与声纹」启用并配置模型或 API Key"
            return
        }
        aiActionError = nil
        summarizingConversationIDs.insert(conversation.startMS)

        let store = store
        let settings = llmSettings
        let dayKey = conversation.segments.first?.day ?? day
        let convNotes = notes(for: conversation)
        let meetingTitle = calendarMeeting(for: conversation)?.title

        let attempts = autoSummaryAttempts
        attempts.clear(day: dayKey, startMS: conversation.startMS)
        Task.detached(priority: .utility) { [weak self] in
            let apiKey = settings.requiresAPIKey ? KeychainSecret.load(account: LLMClient.keychainAccount) : nil
            guard settings.isReady(apiKey: apiKey) else {
                await MainActor.run { [weak self] in
                    self?.summarizingConversationIDs.remove(conversation.startMS)
                    self?.isLLMReady = false
                    self?.aiActionError = "请先在「设置 → AI 与声纹」启用并配置模型或 API Key"
                }
                return
            }
            var actionError: String?
            do {
                let draft = try await LLMClient.summarizeConversation(
                    conversation,
                    notes: convNotes,
                    meetingTitle: meetingTitle,
                    settings: settings,
                    apiKey: apiKey
                )
                let previous = (try? store.conversationSummaries(onDay: dayKey))?
                    .first { $0.conversationStartMS == conversation.startMS }
                let reconciled = ConversationSummaryRecord.reconcileActionItems(
                    incoming: draft.actionItems,
                    previous: previous,
                    filterDismissed: false
                )
                let record = ConversationSummaryRecord(
                    day: dayKey,
                    conversationStartMS: conversation.startMS,
                    conversationEndMS: conversation.endMS,
                    title: draft.title,
                    summary: draft.summary,
                    keyPoints: draft.keyPoints,
                    actionItems: reconciled.actionItems,
                    dismissedActionTasks: reconciled.dismissedActionTasks,
                    model: settings.model
                )
                try store.upsertConversationSummary(record)
            } catch {
                actionError = error.localizedDescription
            }

            await MainActor.run { [weak self] in
                guard let self else { return }
                self.summarizingConversationIDs.remove(conversation.startMS)
                if let actionError {
                    self.aiActionError = "生成 AI 纪要失败：\(actionError)"
                }
                self.reload()
            }
        }
    }

    func revertRefinement(for segment: SegmentRecord) {
        try? store.updateSegmentRefinement(segmentID: segment.id, refinedText: nil, model: nil)
        syncDayTranscriptFile(segment.day)
        reload()
    }

    func deleteConversationSummary(for conversation: Conversation) {
        let dayKey = conversation.segments.first?.day ?? day
        try? store.deleteConversationSummary(day: dayKey, conversationStartMS: conversation.startMS)
        reload()
    }

    func jumpToTimeMS(_ ms: Int64?, segmentID: Int64?, in conversation: Conversation) {
        if let segmentID, let exact = conversation.segments.first(where: { $0.id == segmentID }) {
            play(exact)
            return
        }
        if let ms,
           let nearest = conversation.segments.min(by: { abs($0.startMS - ms) < abs($1.startMS - ms) }) {
            play(nearest)
            return
        }
        if let first = conversation.segments.first {
            play(first)
        }
    }

    nonisolated private static func buildOverlapCandidates(
        for segments: [SegmentRecord],
        store: Store,
        chunkDevices: [Int64: String]
    ) -> [LLMClient.OverlapCandidate] {
        segments.map { seg in
            let primaryDevice = RecordingSourceTier.classify(deviceName: chunkDevices[seg.chunkID] ?? "").displayName
            let siblings = (try? store.segments(mergedInto: seg.id)) ?? []
            let alts = siblings.map { sib in
                let sibDevice = RecordingSourceTier.classify(deviceName: chunkDevices[sib.chunkID] ?? "").displayName
                return LLMClient.OverlapCandidate.Alternative(device: sibDevice, text: sib.text)
            }
            return LLMClient.OverlapCandidate(
                segmentID: seg.id,
                startMS: seg.startMS,
                speaker: seg.displaySpeaker,
                primaryDevice: primaryDevice,
                primaryText: seg.text,
                alternatives: alts
            )
        }
    }

    func handleCallEnded() {
        pendingPostCallSummary.set(true)
        if failed > 0 {
            retryFailed()
        } else {
            kick()
        }
        callEndedSummaryWork?.cancel()
        callEndedBackupSummaryWork?.cancel()

        let primary = DispatchWorkItem { [weak self] in
            self?.checkSettledConversationsForAutoSummary()
        }
        callEndedSummaryWork = primary
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: primary)

        let backup = DispatchWorkItem { [weak self] in
            guard let self, self.pendingPostCallSummary.get() else { return }
            self.checkSettledConversationsForAutoSummary(clearPostCallWhenIdle: true)
        }
        callEndedBackupSummaryWork = backup
        DispatchQueue.main.asyncAfter(deadline: .now() + 12, execute: backup)
    }

    func dismissAutoSummaryBanner() {
        autoSummaryDismissWork?.cancel()
        autoSummaryDismissWork = nil
        recentAutoSummaryBanner = nil
    }

    private func showAutoSummaryBanner(_ summary: ConversationSummaryRecord) {
        autoSummaryDismissWork?.cancel()
        recentAutoSummaryBanner = summary
        let convStart = summary.conversationStartMS
        let work = DispatchWorkItem { [weak self] in
            if self?.recentAutoSummaryBanner?.conversationStartMS == convStart {
                self?.recentAutoSummaryBanner = nil
            }
        }
        autoSummaryDismissWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 18, execute: work)
    }

    nonisolated private static func runAutoLLMEnhancements(
        chunk: ChunkRecord,
        store: Store,
        settings: LLMSettings,
        meetings: [CalendarMeeting],
        isCallCurrentlyActive: Bool,
        immediateAfterCallEnd: Bool = false,
        attempts: AutoSummaryAttemptTracker,
        onGeneratingChange: (@Sendable (Bool) -> Void)? = nil
    ) async -> (created: [ConversationSummaryRecord], errors: [String]) {
        let apiKey = KeychainSecret.load(account: LLMClient.keychainAccount)
        guard settings.isReady(apiKey: apiKey) else { return ([], []) }

        let chunks = (try? store.chunks(onDay: chunk.day)) ?? []
        let deviceMap = Dictionary(uniqueKeysWithValues: chunks.map { ($0.id, $0.deviceName) })

        if settings.autoOptimizeOverlaps {
            let allVisible = (try? store.segments(onDay: chunk.day)) ?? []
            let targets = allVisible.filter { $0.mergedSourceTiers.count >= 2 && $0.refinedModel == nil }
            if !targets.isEmpty {
                let candidates = buildOverlapCandidates(for: targets, store: store, chunkDevices: deviceMap)
                if let updates = try? await LLMClient.refineSegments(candidates, settings: settings, apiKey: apiKey) {
                    let updateMap = Dictionary(uniqueKeysWithValues: updates.map { ($0.segmentID, $0.refinedText) })
                    let targetMap = Dictionary(uniqueKeysWithValues: targets.map { ($0.id, $0) })
                    try? store.transaction {
                        for target in targets {
                            if let refined = updateMap[target.id] {
                                try store.updateSegmentRefinement(segmentID: target.id, refinedText: refined, model: settings.model)
                            } else {
                                let preserved = targetMap[target.id]?.refinedText
                                try store.updateSegmentRefinement(segmentID: target.id, refinedText: preserved, model: settings.model)
                            }
                        }
                    }
                }
            }
        }

        if settings.autoSummarizeConversations {
            return await Self.summarizeSettledConversations(
                onDay: chunk.day,
                store: store,
                settings: settings,
                apiKey: apiKey,
                meetings: meetings,
                isCallCurrentlyActive: isCallCurrentlyActive,
                immediateAfterCallEnd: immediateAfterCallEnd,
                attempts: attempts,
                onGeneratingChange: onGeneratingChange
            )
        }
        return ([], [])
    }

    func rollToTodayIfNeeded() {
        let today = DayTime.dayKey(for: Date())
        guard today != lastAutoTrackedToday else { return }
        let previousToday = lastAutoTrackedToday
        lastAutoTrackedToday = today
        if day == previousToday {
            day = today
        } else {
            reload()
        }
    }

    private func registerDayRolloverObservers() {
        guard dayChangeObservers.isEmpty else { return }
        let calObs = NotificationCenter.default.addObserver(
            forName: .NSCalendarDayChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.rollToTodayIfNeeded()
            }
        }
        let wakeObs = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.rollToTodayIfNeeded()
            }
        }
        dayChangeObservers = [calObs, wakeObs]
    }

    private func startAutoSummarySettlementTimer() {
        autoSummaryTimer?.invalidate()
        autoSummaryTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.rollToTodayIfNeeded()
                if self.failed > 0 && self.run == nil {
                    self.retryFailed()
                }
                self.checkSettledConversationsForAutoSummary()
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
            self?.checkSettledConversationsForAutoSummary()
        }
    }

    private func checkSettledConversationsForAutoSummary(clearPostCallWhenIdle: Bool = false) {
        guard llmSettings.enabled, llmSettings.autoSummarizeConversations, !isCheckingAutoSummaries else { return }

        isCheckingAutoSummaries = true
        let today = DayTime.dayKey(for: Date())
        let store = store
        let settings = llmSettings
        let preloadedMeetings: [CalendarMeeting]? = (day == today && calendarAuthorized) ? dayMeetings : nil
        let calendar = calendarContext
        let calendarAuthorized = calendarAuthorized
        let isCallLive = callActiveBox.isCallActive
        let postCallFlag = pendingPostCallSummary
        let immediateAfterCallEnd = !isCallLive && postCallFlag.get()
        let attempts = autoSummaryAttempts
        Task.detached(priority: .utility) { [weak self] in
            let apiKey = settings.requiresAPIKey ? KeychainSecret.load(account: LLMClient.keychainAccount) : nil
            guard settings.isReady(apiKey: apiKey) else {
                await MainActor.run { [weak self] in
                    self?.isCheckingAutoSummaries = false
                }
                return
            }
            let meetings = preloadedMeetings ?? (calendarAuthorized ? calendar.meetings(onDay: today) : [])
            let outcome = await Self.summarizeSettledConversations(
                onDay: today,
                store: store,
                settings: settings,
                apiKey: apiKey,
                meetings: meetings,
                isCallCurrentlyActive: isCallLive,
                immediateAfterCallEnd: immediateAfterCallEnd,
                attempts: attempts,
                onGeneratingChange: { [weak self] generating in
                    Task { @MainActor [weak self] in
                        self?.isGeneratingAutoSummary = generating
                    }
                }
            )
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.isCheckingAutoSummaries = false
                for err in outcome.errors {
                    self.log(.error, "自动生成纪要失败：\(err)")
                }
                if let latest = outcome.created.last {
                    postCallFlag.set(false)
                    self.reload()
                    self.syncDayTranscriptFile(today)
                    self.showAutoSummaryBanner(latest)
                } else if clearPostCallWhenIdle && self.pending == 0 && self.run == nil {
                    postCallFlag.set(false)
                }
            }
        }
    }

    nonisolated private static func contextWindows(from meetings: [CalendarMeeting]) -> [ConversationContextWindow] {
        meetings.map { ConversationContextWindow(id: "\($0.startMS)-\($0.endMS)-\($0.title)", startMS: $0.startMS, endMS: $0.endMS) }
    }

    @discardableResult
    nonisolated private static func summarizeSettledConversations(
        onDay dayKey: String,
        store: Store,
        settings: LLMSettings,
        apiKey: String?,
        meetings: [CalendarMeeting],
        isCallCurrentlyActive: Bool,
        immediateAfterCallEnd: Bool = false,
        attempts: AutoSummaryAttemptTracker,
        onGeneratingChange: (@Sendable (Bool) -> Void)? = nil
    ) async -> (created: [ConversationSummaryRecord], errors: [String]) {
        let segments = (try? store.segments(onDay: dayKey)) ?? []
        guard !segments.isEmpty else { return ([], []) }
        let chunks = (try? store.chunks(onDay: dayKey)) ?? []
        let chunkOrigins = Dictionary(uniqueKeysWithValues: chunks.map { ($0.id, $0.origin) })
        let callEvents = (try? store.callDetectionTimestampsMS(onDay: dayKey, chunks: chunks)) ?? []
        let callChunkIDs = ConversationGrouper.inferCallChunkIDs(
            segments: segments,
            chunks: chunks,
            callEventTimesMS: callEvents
        )
        let windows = contextWindows(from: meetings)
        let conversations = ConversationGrouper.group(
            segments,
            windows: windows,
            callChunkIDs: callChunkIDs,
            chunkOrigins: chunkOrigins,
            callEventTimesMS: callEvents
        )
        guard !conversations.isEmpty else { return ([], []) }

        let nowMS = DayTime.nowMS()

        let existingSummaries = (try? store.conversationSummaries(onDay: dayKey)) ?? []
        let existingMap = Dictionary(uniqueKeysWithValues: existingSummaries.map { ($0.conversationStartMS, $0) })
        let allDayNotes = (try? store.notes(onDay: dayKey)) ?? []
        let speakers = (try? store.speakers()) ?? []
        let selfSpeakerID = speakers.first(where: { $0.isSelf })?.id
        let sampleCounts = (try? store.speakerSampleCounts(model: VoiceprintService.modelName)) ?? [:]
        let hasSelfVoiceprint: Bool = {
            guard let id = selfSpeakerID, let counts = sampleCounts[id] else { return false }
            return counts.enrolled > 0 || counts.labelled > 0
        }()

        var createdRecords: [ConversationSummaryRecord] = []
        var errors: [String] = []
        var notifiedGenerating = false
        defer {
            if notifiedGenerating {
                onGeneratingChange?(false)
            }
        }
        for conv in conversations {
            let existing = existingMap[conv.startMS]
            guard existing == nil || existing!.conversationEndMS < conv.endMS else { continue }
            guard attempts.shouldAttempt(day: dayKey, startMS: conv.startMS, endMS: conv.endMS, nowMS: nowMS) else { continue }
            guard ConversationGrouper.isReadyForAutoSummary(
                conv,
                nowMS: nowMS,
                windows: windows,
                callChunkIDs: callChunkIDs,
                isCallCurrentlyActive: isCallCurrentlyActive,
                immediateAfterCallEnd: immediateAfterCallEnd,
                requireSelfParticipation: hasSelfVoiceprint,
                selfSpeakerID: selfSpeakerID
            ) else { continue }

            let dayNotes = allDayNotes.filter { $0.conversationStartMS == conv.startMS }
            let meetingTitle = CalendarContext.match(conversation: conv, in: meetings)?.title
            if !notifiedGenerating {
                notifiedGenerating = true
                onGeneratingChange?(true)
            }
            do {
                let draft = try await LLMClient.summarizeConversation(
                    conv,
                    notes: dayNotes,
                    meetingTitle: meetingTitle,
                    settings: settings,
                    apiKey: apiKey
                )
                let reconciled = ConversationSummaryRecord.reconcileActionItems(
                    incoming: draft.actionItems,
                    previous: existing,
                    filterDismissed: true
                )
                let record = ConversationSummaryRecord(
                    day: dayKey,
                    conversationStartMS: conv.startMS,
                    conversationEndMS: conv.endMS,
                    title: draft.title,
                    summary: draft.summary,
                    keyPoints: draft.keyPoints,
                    actionItems: reconciled.actionItems,
                    dismissedActionTasks: reconciled.dismissedActionTasks,
                    model: settings.model
                )
                try store.upsertConversationSummary(record)
                attempts.clear(day: dayKey, startMS: conv.startMS)
                createdRecords.append(record)
            } catch {
                attempts.recordFailure(day: dayKey, startMS: conv.startMS, endMS: conv.endMS, nowMS: nowMS)
                errors.append(error.localizedDescription)
            }
        }
        return (createdRecords, errors)
    }

    // MARK: - Local recognition

    func updateWorkspaceGlossaryTerms(_ terms: [String]) {
        guard terms != workspaceTerms else { return }
        workspaceTerms = terms
        rebuildGlossary()
    }

    private func updateQuickNotes(_ texts: [String]) {
        guard texts != quickNotes else { return }
        quickNotes = texts
        rebuildGlossary()
    }

    func updateMeetingParticipantNames(_ names: [String]) {
        guard names != meetingParticipantNames else { return }
        meetingParticipantNames = names
        rebuildGlossary()
    }

    func liveAudioSamples16k(track: LiveUtterance.SpeakerTrack, from startMS: Int64, to endMS: Int64) -> [Float] {
        let source: LiveTranscriber
        switch track {
        case .peer: source = audioRouter.peerLiveTranscriber
        case .me: source = audioRouter.meLiveTranscriber
        case .mixed: source = audioRouter.liveTranscriber
        }
        return source.audioSamples16k(from: startMS, to: endMS)
    }

    func refreshSpeakersFromStore() {
        loadSpeakers()
    }

    private func rebuildGlossary() {
        var seen = Set<String>()
        let names = (speakerNames + meetingParticipantNames).filter { seen.insert($0.lowercased()).inserted }
        updateGlossaryCorrector(GlossaryCorrector(
            terms: workspaceTerms, speakerNames: names, quickNotes: quickNotes
        ))
    }

    func updateGlossaryCorrector(_ corrector: GlossaryCorrector) {
        guard glossaryCorrector != corrector else { return }
        glossaryCorrector = corrector
        speechEngine.setGlossaryCorrector(corrector)
        for track in audioRouter.tracks { track.updateGlossaryCorrector(corrector) }
    }

    func refreshSenseVoiceModelStatus() {
        guard !deletingModel else { return }
        if case .downloading = senseVoiceModelStatus { return }
        modelRevision += 1
        let revision = modelRevision
        Task.detached(priority: .utility) { [weak self] in
            let bytes = SenseVoiceService.modelIsDownloaded ? SenseVoiceService.modelDiskBytes : nil
            await MainActor.run { [weak self] in
                guard let self, revision == self.modelRevision else { return }
                if bytes == nil, case .failed = self.senseVoiceModelStatus { return }
                self.setModelAvailability(bytes: bytes)
            }
        }
    }

    private func setModelAvailability(bytes: Int64?) {
        let changed = hasSenseVoiceModel != (bytes != nil)
        hasSenseVoiceModel = bytes != nil
        senseVoiceModelStatus = bytes.map { .ready(bytes: $0) } ?? .notDownloaded
        if changed && asrBackend == .autoSenseVoice { audioRouter.restartActiveTracks() }
        activateRecognition()
    }

    func downloadSenseVoiceModel() {
        guard !deletingModel else { return }
        switch senseVoiceModelStatus {
        case .downloading, .ready: return
        case .failed, .notDownloaded: break
        }
        modelRevision += 1
        let revision = modelRevision
        senseVoiceModelStatus = .downloading(progress: 0)
        Task {
            do {
                try await SenseVoiceService.shared.prepare { [weak self] progress in
                    Task { @MainActor [weak self] in
                        self?.updateDownloadProgress(progress, revision: revision)
                    }
                }
                let bytes = await Task.detached(priority: .utility) {
                    SenseVoiceService.modelDiskBytes
                }.value
                setModelAvailability(bytes: bytes)
                log(.languagePack, "SenseVoice Small 已就绪")
            } catch {
                senseVoiceModelStatus = .failed(error.localizedDescription)
                log(.languagePack, "SenseVoice 下载失败：\(error.localizedDescription)")
                activateRecognition()
            }
        }
    }

    private func updateDownloadProgress(_ progress: Double, revision: Int) {
        guard revision == modelRevision, case .downloading(let previous) = senseVoiceModelStatus,
              progress.isFinite, progress > previous else { return }
        senseVoiceModelStatus = .downloading(progress: min(progress, 1))
    }

    func deleteSenseVoiceModel() {
        guard !deletingModel else { return }
        if case .downloading = senseVoiceModelStatus { return }
        deletingModel = true
        modelRevision += 1
        Task {
            defer { deletingModel = false }
            do {
                try await SenseVoiceService.shared.unloadAndDeleteModel()
                setModelAvailability(bytes: nil)
                log(.languagePack, "已清理 SenseVoice Small 模型缓存")
            } catch {
                senseVoiceModelStatus = .failed("清理失败：\(error.localizedDescription)")
                activateRecognition()
            }
        }
    }

    // MARK: - Speakers, Local Voiceprint Model & Online Diarization

    func loadSpeakers() {
        speakers = (try? store.speakers()) ?? []
        let names = speakers.filter { !$0.isAnonymous }.map(\.name)
        if names != speakerNames || glossaryCorrector == nil {
            speakerNames = names
            rebuildGlossary()
        }
        speakerSampleCounts = (try? store.speakerSampleCounts(model: VoiceprintService.modelName)) ?? [:]
        onSpeakerLibraryChanged?()
    }

    func refreshVoiceprintModelStatus() {
        if case .downloading = voiceprintModelStatus { return }
        Task.detached(priority: .utility) { [weak self] in
            let status: VoiceprintModelStatus = VoiceprintService.modelIsDownloaded
                ? .ready(bytes: VoiceprintService.modelDiskBytes)
                : .notDownloaded
            await MainActor.run { [weak self] in
                guard let self else { return }
                if case .downloading = self.voiceprintModelStatus { return }
                if self.voiceprintModelStatus != status {
                    self.voiceprintModelStatus = status
                }
            }
        }
    }

    func downloadVoiceprintModel() {
        guard voiceprintModelStatus != .downloading else { return }
        voiceprintModelStatus = .downloading
        let linker = linker
        Task {
            do {
                try await linker.service.prepare()
                voiceprintModelStatus = .ready(bytes: VoiceprintService.modelDiskBytes)
                log(.languagePack, "本机 CAM++ 声纹模型已下载就绪")
                backfillVoiceprints()
            } catch {
                voiceprintModelStatus = .failed(error.localizedDescription)
                log(.error, "声纹模型下载失败：\(error.localizedDescription)")
            }
        }
    }

    func deleteVoiceprintModel() {
        let linker = linker
        Task {
            do {
                try await linker.service.deleteModel()
                voiceprintModelStatus = .notDownloaded
                log(.settingsChanged, "已删除本机 CAM++ 声纹模型缓存")
            } catch {
                voiceprintModelStatus = .failed("删除失败：\(error.localizedDescription)")
            }
        }
    }

    func enrollVoice(for speaker: SpeakerRecord, samples: [Float], replaceExisting: Bool = false) async throws -> (samplesAdded: Int, relinked: Int) {
        let result = try await linker.enroll(speakerID: speaker.id, samples: samples, replaceExisting: replaceExisting)
        refreshVoiceprintModelStatus()
        loadSpeakers()
        reload()
        syncAllTranscriptFiles()
        log(.settingsChanged, "已录入「\(speaker.name)」的声纹（\(result.samplesAdded) 段特征）")
        return result
    }

    func clearEnrollments(for speaker: SpeakerRecord) {
        let linker = linker
        Task {
            _ = try? await linker.clearEnrollments(speakerID: speaker.id)
            loadSpeakers()
            reload()
            syncAllTranscriptFiles()
        }
    }

    func relinkAllSpeakersNow() {
        guard !isRelinking else { return }
        isRelinking = true
        relinkStatusMessage = nil
        let provider = diarizationSettings.provider
        let settings = diarizationSettings
        let store = store
        let linker = linker
        let activeDay = day
        Task.detached(priority: .utility) { [weak self] in
            var message: String
            switch provider {
            case .off:
                message = "说话人区分已关闭，请先选择「本机小模型」或「在线服务 API」"
            case .localModel:
                do {
                    var batches = 0
                    while batches < 50 {
                        let processed = try await linker.makeMissingVoiceprints(limit: 300)
                        if processed == 0 { break }
                        batches += 1
                    }
                    let changed = try await linker.relinkAll()
                    message = changed > 0
                        ? "已完成声纹匹配，更新了 \(changed) 句说话人归属"
                        : "已完成全库声纹扫描，所有句子均为最新状态"
                } catch {
                    message = "声纹匹配失败：\(error.localizedDescription)"
                }
            case .onlineAPI:
                let apiKey = KeychainSecret.load(account: OnlineDiarizer.keychainAccount) ?? ""
                if apiKey.isEmpty {
                    message = "请先填写并保存在线服务的 API Key"
                } else {
                    let chunks = (try? store.chunks(onDay: activeDay))?.filter { $0.audioState == .kept } ?? []
                    var totalUpdated = 0
                    var lastError: String?
                    for chunk in chunks {
                        do {
                            totalUpdated += try await OnlineDiarizer.processChunk(chunk, store: store, settings: settings, apiKey: apiKey)
                        } catch {
                            lastError = error.localizedDescription
                        }
                    }
                    _ = try? store.reconcileOverlappingSegments(onDay: activeDay)
                    if let lastError, totalUpdated == 0 {
                        message = "在线识别失败：\(lastError)"
                    } else {
                        message = "在线识别完成，已更新当天 \(totalUpdated) 句说话人"
                    }
                }
            }
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.isRelinking = false
                self.relinkStatusMessage = message
                self.refreshVoiceprintModelStatus()
                self.loadSpeakers()
                self.reload()
                self.syncAllTranscriptFiles()
            }
        }
    }

    func testOnlineDiarization(apiKey: String) {
        guard !isTestingOnlineAPI else { return }
        isTestingOnlineAPI = true
        onlineTestResult = nil
        let settings = diarizationSettings
        Task {
            do {
                let okMsg = try await OnlineDiarizer.testConnection(settings: settings, apiKey: apiKey)
                onlineTestResult = (true, okMsg)
            } catch {
                onlineTestResult = (false, error.localizedDescription)
            }
            isTestingOnlineAPI = false
        }
    }

    @discardableResult
    func addSpeaker(name: String, isSelf: Bool = false) -> SpeakerRecord? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let id = isSelf ? "spk_self" : "spk_\(UUID().uuidString.prefix(8).lowercased())"
        let record = SpeakerRecord(id: id, name: trimmed, isSelf: isSelf, source: .manual, updatedMS: DayTime.nowMS())
        try? store.upsertSpeaker(record)
        loadSpeakers()
        return record
    }

    func renameSpeaker(_ speaker: SpeakerRecord, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != speaker.name else { return }
        try? store.renameSpeaker(id: speaker.id, name: trimmed)
        loadSpeakers()
        reload()
        syncAllTranscriptFiles()
    }

    func deleteSpeaker(_ speaker: SpeakerRecord) {
        try? store.deleteSpeaker(id: speaker.id)
        if searchSpeakerID == speaker.id { searchSpeakerID = nil }
        loadSpeakers()
        reload()
        syncAllTranscriptFiles()
    }

    var hasSelfVoiceprint: Bool {
        guard let selfSpeaker = speakers.first(where: { $0.isSelf }),
              let counts = speakerSampleCounts[selfSpeaker.id] else {
            return false
        }
        return counts.enrolled > 0 || counts.labelled > 0
    }

    func ensureSelfSpeaker() -> SpeakerRecord {
        if let existing = speakers.first(where: { $0.isSelf }) { return existing }
        return addSpeaker(name: "我", isSelf: true)
            ?? SpeakerRecord(id: "spk_self", name: "我", isSelf: true, source: .manual, updatedMS: DayTime.nowMS())
    }

    func assignSpeaker(_ speaker: SpeakerRecord?, to segment: SegmentRecord) {
        let linker = linker
        let useLocalModel = diarizationSettings.provider == .localModel
        Task {
            let outcome = try? await linker.label(segment, as: speaker)
            refreshVoiceprintModelStatus()
            loadSpeakers()
            reload()
            syncDayTranscriptFile(segment.day)
            if let outcome, outcome.newlyLinked > 0, let name = outcome.speakerName {
                showLinkBanner(
                    message: "已把当天另外 \(outcome.newlyLinked) 句声音相似的关联到「\(name)」",
                    outcome: outcome
                )
            }
            // Propagate to earlier days in the background without blocking the active day.
            Task.detached(priority: .utility) { [weak self] in
                if useLocalModel, speaker != nil, VoiceprintService.modelIsDownloaded {
                    _ = try? await linker.makeMissingVoiceprints(limit: 400)
                }
                let changed = (try? await linker.relinkAll()) ?? 0
                if changed > 0 {
                    await MainActor.run { [weak self] in
                        self?.loadSpeakers()
                        self?.reload()
                        self?.syncAllTranscriptFiles()
                    }
                }
            }
        }
    }

    func confirmSuggestion(for segment: SegmentRecord) {
        guard let speakerID = segment.speakerID,
              let speaker = speakers.first(where: { $0.id == speakerID }) else { return }
        assignSpeaker(speaker, to: segment)
    }

    func rejectSuggestion(for segment: SegmentRecord) {
        let linker = linker
        Task {
            _ = try? await linker.reject(segment)
            loadSpeakers()
            reload()
            syncDayTranscriptFile(segment.day)
        }
    }

    func undoLastLink() {
        guard let banner = linkBanner else { return }
        dismissLinkBanner()
        let linker = linker
        Task {
            try? await linker.undo(banner.outcome)
            loadSpeakers()
            reload()
            syncDayTranscriptFile(day)
        }
    }

    func dismissLinkBanner() {
        bannerDismissWork?.cancel()
        bannerDismissWork = nil
        linkBanner = nil
    }

    private func showLinkBanner(message: String, outcome: SpeakerLinker.Outcome) {
        bannerDismissWork?.cancel()
        let banner = LinkBanner(message: message, outcome: outcome)
        linkBanner = banner
        let work = DispatchWorkItem { [weak self] in
            if self?.linkBanner?.id == banner.id { self?.linkBanner = nil }
        }
        bannerDismissWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: work)
    }

    func assignSpeaker(_ speaker: SpeakerRecord?, toSegments segments: [SegmentRecord]) {
        guard !segments.isEmpty else { return }
        let linker = linker
        let useLocalModel = diarizationSettings.provider == .localModel
        Task {
            var lastOutcome: SpeakerLinker.Outcome?
            for segment in segments {
                lastOutcome = try? await linker.label(segment, as: speaker)
            }
            refreshVoiceprintModelStatus()
            loadSpeakers()
            reload()
            if let day = segments.first?.day {
                syncDayTranscriptFile(day)
            }
            if let outcome = lastOutcome, outcome.newlyLinked > 0, let name = outcome.speakerName {
                showLinkBanner(
                    message: "已把当天另外 \(outcome.newlyLinked) 句声音相似的关联到「\(name)」",
                    outcome: outcome
                )
            }
            Task.detached(priority: .utility) { [weak self] in
                if useLocalModel, speaker != nil, VoiceprintService.modelIsDownloaded {
                    _ = try? await linker.makeMissingVoiceprints(limit: 400)
                }
                let changed = (try? await linker.relinkAll()) ?? 0
                if changed > 0 {
                    await MainActor.run { [weak self] in
                        self?.reload()
                        self?.syncAllTranscriptFiles()
                    }
                }
            }
        }
    }

    func assignSpeaker(_ speaker: SpeakerRecord?, toConversation conversation: Conversation) {
        let linker = linker
        Task {
            var lastOutcome: SpeakerLinker.Outcome?
            for segment in conversation.segments {
                lastOutcome = try? await linker.label(segment, as: speaker)
            }
            loadSpeakers()
            reload()
            if let day = conversation.segments.first?.day {
                syncDayTranscriptFile(day)
            }
            if let outcome = lastOutcome, outcome.newlyLinked > 0, let name = outcome.speakerName {
                showLinkBanner(
                    message: "已把当天另外 \(outcome.newlyLinked) 句声音相似的关联到「\(name)」",
                    outcome: outcome
                )
            }
            Task.detached(priority: .utility) { [weak self] in
                let changed = (try? await linker.relinkAll()) ?? 0
                if changed > 0 {
                    await MainActor.run { [weak self] in
                        self?.reload()
                        self?.syncAllTranscriptFiles()
                    }
                }
            }
        }
    }

    /// Extracts voiceprints for existing sentences that do not have one yet, then links them.
    private func backfillVoiceprints() {
        guard diarizationSettings.provider == .localModel, VoiceprintService.modelIsDownloaded else { return }
        let linker = linker
        Task.detached(priority: .utility) { [weak self] in
            var extracted = 0
            var batches = 0
            while batches < 50 {
                let batch = (try? await linker.makeMissingVoiceprints(limit: 300)) ?? 0
                extracted += batch
                if batch == 0 { break }
                batches += 1
            }
            let changed = (try? await linker.relinkAll()) ?? 0
            if extracted > 0 || changed > 0 {
                await MainActor.run { [weak self] in
                    self?.loadSpeakers()
                    self?.reload()
                    self?.syncAllTranscriptFiles()
                }
            }
        }
    }

    // MARK: - Daily Export Sync

    func syncAllTranscriptFiles(userInitiated: Bool = false) {
        let store = store
        let provider = diarizationSettings.provider
        if userInitiated {
            isSyncing = true
            syncStatusMessage = nil
        }
        Task.detached(priority: .utility) {
            let outputs = (try? DayExporter.syncAllDays(from: store, speakerDiarization: provider)) ?? []
            let totalSentences = outputs.reduce(0) { $0 + $1.sentenceCount }
            let totalChunks = (try? store.chunkCount()) ?? 0
            let pendingCount = (try? store.chunksWithoutTranscript()) ?? 0
            let clock = DayTime.clockString(forMS: DayTime.nowMS())
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.syncedDaysCount = outputs.count
                self.isSyncing = false
                if userInitiated {
                    if !outputs.isEmpty {
                        self.syncStatusMessage = "已同步 \(outputs.count) 天转写（共 \(totalSentences) 句）· \(clock)"
                    } else if pendingCount > 0 {
                        self.syncStatusMessage = "暂无可同步的文字：还有 \(pendingCount) 块录音正在等待转写 · \(clock)"
                    } else if totalChunks > 0 {
                        self.syncStatusMessage = "暂无可同步的文字：已录 \(totalChunks) 块录音均未识别到人声（可去「存储与设置」看收音电平）· \(clock)"
                    } else {
                        self.syncStatusMessage = "暂无录音和转写记录 · \(clock)"
                    }
                }
            }
        }
    }

    private func syncDayTranscriptFile(_ dayKey: String) {
        let store = store
        let provider = diarizationSettings.provider
        Task.detached(priority: .utility) {
            _ = try? DayExporter.syncDay(dayKey, from: store, speakerDiarization: provider)
        }
    }

    // MARK: - From the queue

    private func handle(_ event: TranscriptionEvent) {
        switch event {
        case .finished(let chunkID, let state, let sentences):
            let store = store
            let linker = linker
            let tracks = audioRouter.tracks
            let settings = diarizationSettings
            let llm = llmSettings
            let meetingsSnapshot = day == DayTime.dayKey(for: Date()) ? dayMeetings : []
            let callBox = callActiveBox
            let postCallFlag = pendingPostCallSummary
            let attempts = autoSummaryAttempts
            Task.detached(priority: .utility) { [weak self] in
                var createdSummaries: [ConversationSummaryRecord] = []
                var summaryErrors: [String] = []
                if let chunk = try? store.chunk(id: chunkID) {
                    for track in tracks { track.discardFinalized(before: chunk.endMS) }
                    if state == .done, sentences > 0 {
                        switch settings.provider {
                        case .off:
                            _ = try? store.reconcileOverlappingSegments(onDay: chunk.day)
                        case .localModel:
                            if VoiceprintService.modelIsDownloaded {
                                try? await linker.makeVoiceprints(chunk: chunk)
                                _ = try? await linker.relink(day: chunk.day)
                            } else {
                                _ = try? store.reconcileOverlappingSegments(onDay: chunk.day)
                            }
                        case .onlineAPI:
                            if let apiKey = KeychainSecret.load(account: OnlineDiarizer.keychainAccount), !apiKey.isEmpty {
                                _ = try? await OnlineDiarizer.processChunk(chunk, store: store, settings: settings, apiKey: apiKey)
                            }
                            _ = try? store.reconcileOverlappingSegments(onDay: chunk.day)
                        }
                        await self?.onChunkTranscribedForTranslation?(chunkID)
                        let chunkMeetings = meetingsSnapshot.isEmpty ? CalendarContext().meetings(onDay: chunk.day) : meetingsSnapshot
                        let isCallLive = callBox.isCallActive
                        let outcome = await Self.runAutoLLMEnhancements(
                            chunk: chunk,
                            store: store,
                            settings: llm,
                            meetings: chunkMeetings,
                            isCallCurrentlyActive: isCallLive,
                            immediateAfterCallEnd: !isCallLive && postCallFlag.get(),
                            attempts: attempts,
                            onGeneratingChange: { [weak self] generating in
                                Task { @MainActor [weak self] in
                                    self?.isGeneratingAutoSummary = generating
                                }
                            }
                        )
                        createdSummaries = outcome.created
                        summaryErrors = outcome.errors
                        if !createdSummaries.isEmpty {
                            postCallFlag.set(false)
                        }
                    }
                    _ = try? DayExporter.syncDay(chunk.day, from: store, speakerDiarization: settings.provider)
                    await MainActor.run { [weak self, summaryErrors, createdSummaries] in
                        self?.rollToTodayIfNeeded()
                        self?.loadSpeakers()
                        self?.scheduleReload()
                        for err in summaryErrors {
                            self?.log(.error, "自动生成纪要失败：\(err)")
                        }
                        if let latest = createdSummaries.last {
                            self?.showAutoSummaryBanner(latest)
                        }
                    }
                }
            }
        case .failed(_, let reason):
            log(.transcriptionFailed, reason)
            scheduleReload()
        }
    }

    private func scheduleReload() {
        reloadWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.reload()
            self?.refreshPending()
        }
        reloadWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    private func refreshPending() {
        let store = store
        let queue = queue
        Task.detached(priority: .utility) { [weak self] in
            let failedCount = (try? store.transcriptCounts()[.failed]) ?? 0
            let pendingCount = await queue.untranscribedCount()
            await MainActor.run { [weak self] in
                guard let self else { return }
                if self.failed != failedCount { self.failed = failedCount }
                if self.pending != pendingCount { self.pending = pendingCount }
            }
        }
    }
}

private final class CallActiveBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _provider: (@Sendable () -> Bool)?

    var provider: (@Sendable () -> Bool)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _provider
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _provider = newValue
        }
    }

    var isCallActive: Bool {
        provider?() ?? false
    }
}

private final class PostCallFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    func set(_ value: Bool) {
        lock.lock()
        flag = value
        lock.unlock()
    }

    func get() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return flag
    }
}

/// Prevents the 60-second auto-summary timer from endlessly retrying a failing LLM call
/// on the exact same conversation end timestamp (e.g. offline Ollama or exhausted quota).
private final class AutoSummaryAttemptTracker: @unchecked Sendable {
    private struct Entry {
        var endMS: Int64
        var failures: Int
        var lastFailedMS: Int64
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private let cooldownMS: Int64 = 30 * 60_000

    private func key(day: String, startMS: Int64) -> String { "\(day)#\(startMS)" }

    func shouldAttempt(day: String, startMS: Int64, endMS: Int64, nowMS: Int64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = entries[key(day: day, startMS: startMS)] else { return true }
        if entry.endMS != endMS { return true }
        if entry.failures < 2 { return true }
        return (nowMS - entry.lastFailedMS) >= cooldownMS
    }

    func recordFailure(day: String, startMS: Int64, endMS: Int64, nowMS: Int64) {
        lock.lock()
        defer { lock.unlock() }
        let k = key(day: day, startMS: startMS)
        if var existing = entries[k], existing.endMS == endMS {
            existing.failures += 1
            existing.lastFailedMS = nowMS
            entries[k] = existing
        } else {
            entries[k] = Entry(endMS: endMS, failures: 1, lastFailedMS: nowMS)
        }
    }

    func clear(day: String, startMS: Int64) {
        lock.lock()
        defer { lock.unlock() }
        entries.removeValue(forKey: key(day: day, startMS: startMS))
    }

    func reset() {
        lock.lock()
        defer { lock.unlock() }
        entries.removeAll()
    }
}

#if EARPIECE_HUD_TESTS
// Run in an isolated test executable, without launching the app or starting audio capture.
extension TranscriptController {
    static func testLiveSnapshotAndMeetingRetry() async throws {
        let previous = StorageLayout.applicationSupportDirectory
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        StorageLayout.useRoot(root)
        defer {
            StorageLayout.useRoot(previous)
            try? FileManager.default.removeItem(at: root)
        }
        let store = try Store(url: StorageLayout.databaseURL)
        let settings = SettingsStore(store: store)
        var saved = AppSettings()
        saved.peerLanguageMode = .chinese
        try settings.save(saved)
        let recorder = RecorderController(store: store, settingsStore: settings)
        recorder.testMeetingRetry()
        precondition(recorder.settings.peerLanguageMode == .chinese)

        let controller = TranscriptController(store: store, settings: saved) { _, _ in }
        let coordinator = CopilotCoordinator(recorder: recorder, transcript: controller)
        await coordinator.testQueuedChatsStopWhenModelDisabled()
        for index in 0..<12 { controller.addManualTodo("Task \(index)") }
        for _ in 0..<200 where controller.pendingTodoWrites > 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        let todos = try store.manualTodos()
        precondition(controller.todoState.writeError == nil && Set(todos.map(\.task)).count == 12)
        controller.isRecordingLive = true
        let peer = LiveUtterance(startMS: DayTime.nowMS(), text: "Which version?", isFinal: true, track: .peer)
        controller.receive(track: .peer, finalized: [peer], volatile: nil)
        await controller.liveSnapshotWork?.value
        controller.liveSnapshotQueue.sync {}
        precondition(FileManager.default.fileExists(atPath: StorageLayout.liveTranscriptURL.path))
        controller.updateLiveTranslation(utteranceID: peer.id, translatedText: "哪个版本？")
        controller.updateLiveSpeaker(utteranceID: peer.id, name: "Alice", origin: .voiceprint)
        await controller.liveSnapshotWork?.value
        controller.liveSnapshotQueue.sync {}
        let mcp = EarpieceMCPServer.makeDefault(store: store)
        let request = #"{"jsonrpc":"2.0","method":"tools/call","id":1,"params":{"name":"read_live_transcript","arguments":{}}}"#
        let response = await mcp.handleMessageData(Data(request.utf8))
        let text = String(decoding: response ?? Data(), as: UTF8.self)
        precondition(text.contains("Alice") && text.contains("哪个版本？"))
        controller.receive(track: .peer, finalized: [peer], volatile: nil)
        precondition(controller.live.finalized.first?.speakerName == "Alice")
        precondition(controller.live.finalized.first?.translatedText == "哪个版本？")
        let pending = controller.liveSnapshotWork
        controller.stopLiveSession()
        await pending?.value
        controller.liveSnapshotQueue.sync {}
        precondition(!FileManager.default.fileExists(atPath: StorageLayout.liveTranscriptURL.path))
    }

    static func testSenseVoiceIntegration() throws {
        let original = StorageLayout.applicationSupportDirectory
        let root = URL(fileURLWithPath: "/tmp/earpiece-sv-ui/\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        StorageLayout.useRoot(root)
        defer { StorageLayout.useRoot(original) }
        let store = try Store(url: StorageLayout.databaseURL)
        let speaker = SpeakerRecord(id: "sv-test", name: "王晔", updatedMS: 1)
        try store.upsertSpeaker(speaker)
        var settings = AppSettings()
        settings.asrBackend = .appleSystem
        let controller = TranscriptController(store: store, settings: settings) { _, _ in }
        controller.updateWorkspaceGlossaryTerms(["VexDB"])
        controller.updateQuickNotes(["CoreML"])
        precondition(controller.glossaryCorrector == GlossaryCorrector(
            terms: ["VexDB"], speakerNames: ["王晔"], quickNotes: ["CoreML"]
        ))
        controller.updateWorkspaceGlossaryTerms([])
        precondition(controller.glossaryCorrector?.correct("vexdb coreml") == "vexdb CoreML")
        var libraryChanges = 0
        controller.onSpeakerLibraryChanged = { libraryChanges += 1 }
        controller.renameSpeaker(speaker, to: "磐维")
        precondition(libraryChanges == 1)
        controller.onSpeakerLibraryChanged = nil
        controller.updateQuickNotes([])
        controller.updateMeetingParticipantNames(["磐维", "Alice", "alice"])
        precondition(controller.glossaryCorrector == GlossaryCorrector(speakerNames: ["磐维", "Alice"]))
        controller.updateMeetingParticipantNames([])
        for track in [LiveUtterance.SpeakerTrack.me, .peer, .mixed] {
            precondition(controller.liveAudioSamples16k(track: track, from: 0, to: 1000).isEmpty)
        }
        precondition(controller.glossaryCorrector == GlossaryCorrector(speakerNames: ["磐维"]))

        controller.appleReadiness = .notAllowed
        controller.senseVoiceModelStatus = .downloading(progress: 0)
        let revision = controller.modelRevision
        controller.updateDownloadProgress(0.5, revision: revision)
        controller.updateDownloadProgress(0.2, revision: revision)
        controller.updateDownloadProgress(1, revision: revision - 1)
        precondition(controller.senseVoiceModelStatus == .downloading(progress: 0.5))
        controller.setModelAvailability(bytes: 123)
        controller.updateDownloadProgress(1, revision: revision)
        precondition(controller.senseVoiceModelStatus == .ready(bytes: 123))
        precondition(controller.readiness == .notAllowed)
        settings.asrBackend = .autoSenseVoice
        controller.applySettings(settings)
        precondition(controller.readiness == .ready)
        controller.setModelAvailability(bytes: nil)
        precondition(controller.readiness == .notAllowed)
        precondition(controller.audioRouter.tracks.allSatisfy { !$0.isActive })
    }

    static func testCopilotIntegration() async throws {
        try await testLiveSnapshotAndMeetingRetry()
        try await MeetingWindowInspector.testPollingLifecycle()
        try testSenseVoiceIntegration()
        let root = URL(fileURLWithPath: "/tmp/earpiece-w1-hud/\(UUID().uuidString)", isDirectory: true)
        StorageLayout.useRoot(root)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = try Store(url: StorageLayout.databaseURL)
        var settings = AppSettings()
        settings.llm.enabled = false
        settings.llm.baseURL = "http://localhost:11434/v1"
        let controller = TranscriptController(store: store, settings: settings) { _, _ in }
        controller.setPeerLanguageMode(.english)
        precondition(controller.speechEngine.peerLocale == Locale(identifier: "en-US"))
        precondition(controller.audioRouter.peerLiveTranscriber.locale == Locale(identifier: "en-US"))
        controller.setPeerLanguageMode(.bilingualAuto)
        precondition(controller.speechEngine.peerLocale == nil)
        precondition(!controller.audioRouter.peerLiveTranscriber.isActive)

        controller.isRecordingLive = true
        let peer = LiveUtterance(startMS: 10, text: "Which version?", isFinal: true, track: .peer)
        let me = LiveUtterance(startMS: 20, text: "第二版", isFinal: true, track: .me)
        var callback: [LiveUtterance] = []
        controller.onLiveTurnUpdate = { final, _ in callback = final }
        controller.receive(track: .me, finalized: [me], volatile: nil)
        controller.receive(track: .peer, finalized: [peer], volatile: nil)
        precondition(callback == [peer, me])
        controller.updateLiveTranslation(utteranceID: peer.id, translatedText: "哪个版本？")
        let draft = LiveUtterance(startMS: 21, text: "OK", isFinal: false, track: .peer)
        controller.receive(track: .peer, finalized: [peer], volatile: draft)
        controller.receive(track: .me, finalized: [me], volatile: LiveUtterance(
            startMS: 19, text: "嗯", isFinal: false, track: .me))
        precondition(controller.liveUtterances.map(\.startMS) == [10, 19, 20, 21])
        precondition(controller.live.volatile == draft)
        let mapped = controller.live.finalized.map { CopilotCoordinator.turn($0) }
        precondition(mapped.map(\.role) == [.peer, .me])
        precondition(mapped.first?.translatedText == "哪个版本？")
        precondition(mapped.first?.id == peer.id.uuidString)
        controller.liveSnapshotWork?.cancel()

        let day = "2026-01-01"
        var chunk = ChunkRecord(startMS: 10, durationMS: 1000, day: day,
                                filePath: root.appendingPathComponent("test.caf").path, byteCount: 0, deviceName: "Test")
        try store.insertChunk(&chunk)
        try store.saveDraftSegments([SegmentRecord(chunkID: chunk.id, startMS: 10, endMS: 20,
                                                   day: day, text: peer.text, speakerLabel: "对方")], forChunkID: chunk.id)
        let segment = try store.segments(chunkID: chunk.id)[0]
        controller.persistSegmentTranslation(segmentID: segment.id, translatedText: "初稿", day: day)
        let firstExport = controller.translationExports[day]
        controller.persistSegmentTranslation(segmentID: segment.id, translatedText: "哪个版本？", day: day)
        precondition(firstExport?.isCancelled == true)
        await controller.translationExports[day]?.value
        let directory = StorageLayout.dayDirectory(root: StorageLayout.transcriptsDirectory, day: day)
        for name in [DayExporter.transcriptMarkdownName, DayExporter.transcriptJSONName] {
            let file = directory.appendingPathComponent(name)
            for _ in 0..<100 where !FileManager.default.fileExists(atPath: file.path) {
                try await Task.sleep(for: .milliseconds(20))
            }
            let exported = try String(contentsOf: file, encoding: .utf8)
            precondition(exported.contains("哪个版本？") && !exported.contains("初稿"))
        }
        let saved = try store.segments(chunkID: chunk.id)[0]
        precondition(saved.text == peer.text && saved.translatedText == "哪个版本？")

        let recorder = RecorderController(store: store, settingsStore: SettingsStore(store: store))
        let coordinator = CopilotCoordinator(recorder: recorder, transcript: controller)
        recorder.onSettingsChanged = { [weak coordinator] in coordinator?.applySettings($0) }
        let profile = CopilotWorkspaceProfile(name: "Test")
        coordinator.saveWorkspaceProfile(profile)
        let profiles = try store.copilotWorkspaceProfiles()
        precondition(profiles.count == 1 && profiles[0].name == "Test")
        coordinator.deleteWorkspaceProfile(id: profile.id)
        precondition(coordinator.activeProfileID == nil && coordinator.workspaceProfiles.isEmpty)

        let panel = StealthCopilotPanel.makeStealthPanel(contentRect: NSRect(x: 0, y: 0, width: 420, height: 700))
        precondition(panel.sharingType == .none && panel.canBecomeKey && !panel.canBecomeMain)
        precondition(!panel.styleMask.contains(.titled) && panel.styleMask.contains(.nonactivatingPanel))
        precondition(!panel.isVisible && panel.level == .floating)
        try await coordinator.testOfflinePipeline(root: root, draft: draft, chunkID: chunk.id)
    }
}
#endif
