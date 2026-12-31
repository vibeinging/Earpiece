import AearAudio
import AearCore
import AppKit
import Carbon.HIToolbox
import Combine
import SwiftUI

enum HUDTab: String, CaseIterable { case teleprompter, chat }

@MainActor
final class CopilotCoordinator: ObservableObject {
    @Published private(set) var isHUDVisible = false
    @Published private(set) var isHUDCollapsed = false
    var peerLanguageMode: PeerLanguageMode { settings.peerLanguageMode }
    var autoPromptEnabled: Bool { settings.copilotEnabled && settings.autoPromptEnabled }
    var autoTranslateEnabled: Bool { settings.copilotEnabled && settings.translatesPeerSpeech }
    var automationUnavailable: String? {
        if !settings.copilotEnabled { return "请先在「备战与设置」中启用实时副驾。" }
        if !ready { return "请先在「备战与设置」中配置并启用 AI 模型。" }
        return nil
    }
    @Published private(set) var workspaceProfiles: [CopilotWorkspaceProfile] = []
    @Published private(set) var activeProfileID: String?
    @Published private(set) var activeBrief: WorkspaceBrief? {
        didSet { transcript.updateWorkspaceGlossaryTerms(activeBrief?.glossaryTerms ?? []) }
    }
    @Published private(set) var isIndexingWorkspace = false
    @Published private(set) var insight = CopilotInsightSnapshot()
    @Published private(set) var insightHistory: [ArchivedInsight] = []
    @Published private(set) var liveTurns: [CopilotTurn] = []
    @Published var sessionGoal = ""
    @Published var activeTab: HUDTab = .teleprompter
    @Published private(set) var chatMessages: [CopilotChatMessage] = []
    @Published var chatInputText = ""
    @Published private(set) var hasUnreadInsight = false
    @Published var isTranscriptExpanded = false
    @Published var isEditingWorkspace = false
    private var chatSend: Task<Void, Never>?
    private var chatClear: Task<Void, Never>?

    // Independent state for MainWindow built-in Agent Chat (`AppAgentChatView`) so typing,
    // streaming, citation previews, and live call resets never interfere with the Stealth HUD.
    @Published var appChatInputText = ""
    @Published private(set) var appChatMessages: [CopilotChatMessage] = []
    @Published private(set) var appChatNotice: String?
    @Published private(set) var appChatSourcePreview: SourcePreview?
    @Published private(set) var appChatPreviewedMeetingHit: HistoricalMeetingHit?
    private var appChatSend: Task<Void, Never>?
    private var appChatClear: Task<Void, Never>?

    var isRecording: Bool { recorder.status == .recording }
    var isChatStreaming: Bool { chatMessages.last?.isStreaming == true }
    var isAppChatStreaming: Bool { appChatMessages.last?.isStreaming == true }
    var hasActiveInsight: Bool {
        !insight.focus.isEmpty || !insight.subtext.isEmpty || !insight.replies.isEmpty ||
            insight.evidence != nil || !insight.interjectionCue.isEmpty
    }
    @Published private(set) var notice: String?
    @Published private(set) var isGeneratingAutoSummary = false
    @Published private(set) var recentAutoSummary: ConversationSummaryRecord?
    @Published private(set) var sourcePreview: SourcePreview? { didSet { resizeHUD() } }
    @Published private(set) var previewedMeetingHit: HistoricalMeetingHit?
    @Published private(set) var focusedMeeting: MeetingCopilotEngine.FocusedMeetingBrief?
    @Published var cloudDocsConfig = CloudDocsConfiguration()
    @Published private(set) var cachedCloudDocs: [CachedCloudDocRecord] = []
    @Published private(set) var larkCLIStatus = LarkCLIStatus()
    @Published private(set) var isSyncingCloudDocs = false
    @Published private(set) var cloudDocsNotice: String?
    @Published private(set) var isPreparingMeeting = false
    @Published private(set) var prepStatusMessage: String?
    @Published private(set) var activePrepOutcome: MeetingPrepOutcome?
    @Published private(set) var upcomingCalendarMeeting: CalendarMeeting?
    @Published var isShowingPrepSheet = false

    var activeCheatSheetMarkdown: String {
        let outcomeSheet = activePrepOutcome?.cheatSheetMarkdown.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !outcomeSheet.isEmpty { return outcomeSheet }
        return activeProfile?.preparedCheatSheet.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    var hasPreparedCheatSheet: Bool { !activeCheatSheetMarkdown.isEmpty }

    struct SourcePreview {
        let title: String
        let text: String
        let file: URL?
        var remoteURL: URL? = nil
    }

    struct ArchivedInsight: Identifiable, Equatable {
        let id: UUID
        let timestampMS: Int64
        let snapshot: CopilotInsightSnapshot
    }

    let recorder: RecorderController
    private let transcript: TranscriptController
    private let store: Store
    let cloudDocs: CloudDocsSyncManager
    private let calendarContext = CalendarContext()
    private var backgroundMaintenanceTask: Task<Void, Never>?
    private var autoPreparedCalendarKeys = Set<String>()
    private var lastDraftPrewarmMS: Int64 = 0
    @Published private var settings: AppSettings
    private var panel: NSPanel?
    private let hotkey = GlobalHotkey(binding: HotkeyBinding(keyCode: UInt32(kVK_ANSI_E), modifiers: [.option, .command]))
    private var started = false
    @Published private(set) var inCall = false
    @Published private(set) var participantSnapshot = MeetingParticipantSnapshot()
    @Published private(set) var mentionBannerText: String?
    private let windowInspector = MeetingWindowInspector()
    private let speakerResolver: LiveSpeakerResolver
    private var resolvedSpeakerByUtteranceID: [UUID: (name: String, origin: LiveParticipantSource)] = [:]
    private var speakerResolutionTasks: [UUID: Task<Void, Never>] = [:]
    private var draftMentions: [LiveUtterance.SpeakerTrack: Int64] = [:]
    private var callStartedMS: Int64?
    private var latchedCalendarMeeting: CalendarMeeting?
    private var windowSnapshot = MeetingParticipantSnapshot()
    private var turnDelivery: Task<Void, Never>?
    #if EARPIECE_HUD_TESTS
    private var sawStreamingChat = false
    private var deliveredTurns: [CopilotTurn] = []
    #endif
    private static let defaultExpandedSize = NSSize(width: 428, height: 556)
    private static let minExpandedSize = NSSize(width: 360, height: 360)
    private static let maxExpandedSize = NSSize(width: 1100, height: 1200)
    private static let hudWidthDefaultsKey = "earpiece.hud.width"
    private static let hudHeightDefaultsKey = "earpiece.hud.height"
    private var customExpandedSize: NSSize?
    private var isApplyingHUDFrame = false
    private var panelResizeObserver: NSObjectProtocol?
    private var transcriptCancellables: Set<AnyCancellable> = []
    private var meetingUpdate: Task<Void, Never>?
    private var permissionRefresh: Task<Void, Never>?
    private var demanding = false
    private var index = WorkspaceIndexer()
    private var indexingGeneration = 0
    private var engine: MeetingCopilotEngine
    private var appChatEngine: MeetingCopilotEngine
    private var translator = LiveTranslationService()
    private var configuration: Task<Void, Never>?
    private var indexing: Task<Void, Never>?
    @Published private var apiKey: String?
    private var loadLLMKey: @Sendable () -> String? = {
        KeychainSecret.load(account: LLMClient.keychainAccount)
    }
    private var seen = Set<UUID>()
    private var translations: [UUID: Task<Void, Never>] = [:]
    // Sealed audio can finish transcribing well after a pause, even after the call ends.
    private var translationPausedAt: Int64?
    private var translationPauses: [Range<Int64>] = []
    private var chunks: [Int64: Task<Void, Never>] = [:]
    private var lastChunk: Task<Void, Never>?
    private var previousSessionIDs = Set<UUID>()
    private var latestRawLines: [LiveUtterance] = []

    init(recorder: RecorderController, transcript: TranscriptController) {
        self.recorder = recorder
        self.transcript = transcript
        store = transcript.databaseStore
        cloudDocs = CloudDocsSyncManager(store: transcript.databaseStore)
        speakerResolver = LiveSpeakerResolver(
            store: transcript.databaseStore,
            matcherSettings: recorder.settings.diarization.sensitivity.matcherSettings
        )
        settings = recorder.settings
        activeProfileID = recorder.settings.activeWorkspaceProfileID
        engine = MeetingCopilotEngine(workspaceIndexer: index, store: transcript.databaseStore, cloudDocs: cloudDocs)
        appChatEngine = MeetingCopilotEngine(workspaceIndexer: index, store: transcript.databaseStore, cloudDocs: cloudDocs)
        do {
            workspaceProfiles = try store.copilotWorkspaceProfiles()
        } catch {
            notice = "工作区读取失败，\(error.localizedDescription)"
        }
        cloudDocsConfig = (try? store.cloudDocsConfiguration()) ?? CloudDocsConfiguration()
        sessionGoal = activeProfile?.sessionGoal ?? ""
        #if !EARPIECE_HUD_TESTS
        let savedW = UserDefaults.standard.double(forKey: Self.hudWidthDefaultsKey)
        let savedH = UserDefaults.standard.double(forKey: Self.hudHeightDefaultsKey)
        if savedW >= Self.minExpandedSize.width, savedH >= Self.minExpandedSize.height {
            customExpandedSize = NSSize(
                width: min(savedW, Self.maxExpandedSize.width),
                height: min(savedH, Self.maxExpandedSize.height)
            )
        }
        #endif
        transcript.$isGeneratingAutoSummary
            .sink { [weak self] generating in
                self?.isGeneratingAutoSummary = generating
            }
            .store(in: &transcriptCancellables)
        transcript.$recentAutoSummaryBanner
            .sink { [weak self] summary in
                self?.recentAutoSummary = summary
            }
            .store(in: &transcriptCancellables)
    }

    var activeProfile: CopilotWorkspaceProfile? {
        workspaceProfiles.first { $0.id == activeProfileID }
    }

    func start() {
        guard !started else { return }
        started = true
        transcript.setPeerLanguageMode(peerLanguageMode)
        transcript.onSpeakerLibraryChanged = { [weak self] in
            guard let self else { return }
            self.meetingUpdate = Task { [speakerResolver = self.speakerResolver, previous = self.meetingUpdate] in
                await previous?.value
                await speakerResolver.invalidateCache()
            }
        }
        transcript.onLiveTurnUpdate = { [weak self] finalized, volatile in
            self?.receive(finalized, volatile)
        }
        transcript.onChunkTranscribedForTranslation = { [weak self] id in self?.translateChunk(id) }
        if !hotkey.register(action: { [weak self] in
            Task { @MainActor in self?.toggleHUD() }
        }) {
            notice = "⌥⌘E 已被占用，请从菜单栏打开耳返"
        }
        rebuildWorkspace()
        refreshCloudDocsState()
        startBackgroundMaintenance()
        handleCallStateChanged(isActive: recorder.activeMeeting != nil)
        updateDemand()
    }

    func shutdown() {
        started = false
        inCall = false
        backgroundMaintenanceTask?.cancel()
        backgroundMaintenanceTask = nil
        permissionRefresh?.cancel()
        stopInspection()
        clearSpeakerTasks()
        hideHUD()
        if let panelResizeObserver {
            NotificationCenter.default.removeObserver(panelResizeObserver)
            self.panelResizeObserver = nil
        }
        panel?.contentView = nil
        panel = nil
        hotkey.unregister()
        transcript.onSpeakerLibraryChanged = nil
        transcript.onLiveTurnUpdate = nil
        transcript.onChunkTranscribedForTranslation = nil
        indexing?.cancel()
        configuration?.cancel()
        cancelTranslations()
        retireEngine()
        retireAppChat()
    }

    private func retireAppChat() {
        appChatSend?.cancel()
        appChatClear?.cancel()
        appChatSend = nil
        appChatClear = nil
        Task { [appChatEngine] in
            await appChatEngine.setOnChatUpdate(nil)
            await appChatEngine.resetSession()
        }
    }

    func toggleHUD() {
        isHUDVisible ? hideHUD() : showHUD()
    }

    func showHUD() {
        guard !isHUDVisible else { return }
        if panel == nil {
            let frame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1024, height: 768)
            let created = StealthCopilotPanel.makeStealthPanel(contentRect: .zero)
            panel = created
            let host = NSHostingView(rootView: CopilotHUD(coordinator: self))
            host.sizingOptions = []
            created.contentView = host
            let initialSize = expandedTargetSize(in: frame)
            created.setFrame(
                NSRect(
                    x: max(frame.minX, frame.maxX - initialSize.width - 18),
                    y: max(frame.minY, frame.maxY - initialSize.height - 16),
                    width: initialSize.width,
                    height: initialSize.height
                ),
                display: false
            )
            panelResizeObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didResizeNotification,
                object: created,
                queue: .main
            ) { [weak self, weak created] _ in
                Task { @MainActor [weak self, weak created] in
                    guard let self, let created, !self.isApplyingHUDFrame, !self.isHUDCollapsed else { return }
                    self.updateCustomExpandedSize(created.frame.size, applyToPanel: false)
                }
            }
        }
        resizeHUD()
        panel?.orderFrontRegardless()
        isHUDVisible = true
        updateDemand()
    }

    func hideHUD() {
        panel?.orderOut(nil)
        isHUDVisible = false
        updateDemand()
    }

    func updateCustomExpandedSize(_ size: NSSize, applyToPanel: Bool = true) {
        let clamped = NSSize(
            width: min(max(size.width.rounded(), Self.minExpandedSize.width), Self.maxExpandedSize.width),
            height: min(max(size.height.rounded(), Self.minExpandedSize.height), Self.maxExpandedSize.height)
        )
        customExpandedSize = clamped
        #if !EARPIECE_HUD_TESTS
        UserDefaults.standard.set(Double(clamped.width), forKey: Self.hudWidthDefaultsKey)
        UserDefaults.standard.set(Double(clamped.height), forKey: Self.hudHeightDefaultsKey)
        #endif
        if applyToPanel, !isHUDCollapsed {
            resizeHUD()
        }
    }

    func openSummaryInMainWindow(_ summary: ConversationSummaryRecord) {
        transcript.jumpToConversation(day: summary.day, conversationStartMS: summary.conversationStartMS)
        transcript.dismissAutoSummaryBanner()
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        if NSApp.isHidden {
            NSApp.unhide(nil)
        }
        if let window = NSApp.windows.first(where: {
            !($0 is NSPanel) && $0.level == .normal
                && ($0.styleMask.contains(.titled) || $0.styleMask.contains(.closable))
        }) {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
            window.orderFrontRegardless()
        } else {
            _ = NSApp.delegate?.applicationShouldHandleReopen?(NSApp, hasVisibleWindows: false)
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    func dismissAutoSummary() {
        transcript.dismissAutoSummaryBanner()
    }

    func toggleCollapse() {
        isHUDCollapsed.toggle()
        resizeHUD()
    }

    func selectTab(_ tab: HUDTab) {
        activeTab = tab
        if tab == .teleprompter { hasUnreadInsight = false }
        resizeHUD()
    }

    func setTranscriptExpanded(_ expanded: Bool) {
        isTranscriptExpanded = expanded
    }

    func setEditingWorkspace(_ editing: Bool) {
        isEditingWorkspace = editing
        if editing { isShowingPrepSheet = false }
        resizeHUD()
        if editing, let panel {
            NSApp.activate(ignoringOtherApps: true)
            panel.makeKeyAndOrderFront(nil)
        }
    }

    func setShowingPrepSheet(_ showing: Bool) {
        isShowingPrepSheet = showing
        if showing {
            isEditingWorkspace = false
            refreshUpcomingCalendarMeeting()
        }
        resizeHUD()
        if showing, let panel {
            NSApp.activate(ignoringOtherApps: true)
            panel.makeKeyAndOrderFront(nil)
        }
    }

    private func expandedTargetSize(in bounds: NSRect) -> NSSize {
        let preferred = customExpandedSize ?? Self.defaultExpandedSize
        let maxW = max(Self.minExpandedSize.width, min(Self.maxExpandedSize.width, bounds.width - 24))
        let maxH = max(Self.minExpandedSize.height, min(Self.maxExpandedSize.height, bounds.height - 32))
        return NSSize(
            width: min(max(preferred.width, Self.minExpandedSize.width), maxW),
            height: min(max(preferred.height, Self.minExpandedSize.height), maxH)
        )
    }

    private func hudFrame(from frame: NSRect, in bounds: NSRect) -> NSRect {
        let target: NSSize = isHUDCollapsed ? NSSize(width: 256, height: 40) : expandedTargetSize(in: bounds)
        return NSRect(x: max(bounds.minX, min(frame.maxX, bounds.maxX) - target.width),
                      y: max(bounds.minY, min(frame.maxY, bounds.maxY) - target.height),
                      width: target.width, height: target.height)
    }

    private func resizeHUD() {
        guard let panel, let bounds = (panel.screen ?? NSScreen.main)?.visibleFrame else { return }
        isApplyingHUDFrame = true
        defer { isApplyingHUDFrame = false }
        if isHUDCollapsed {
            if panel.styleMask.contains(.resizable) {
                panel.styleMask.remove(.resizable)
                panel.sharingType = .none
            }
            panel.minSize = NSSize(width: 256, height: 40)
            panel.maxSize = NSSize(width: 256, height: 40)
        } else {
            if !panel.styleMask.contains(.resizable) {
                panel.styleMask.insert(.resizable)
                panel.sharingType = .none
            }
            panel.minSize = Self.minExpandedSize
            panel.maxSize = Self.maxExpandedSize
        }
        let frame = hudFrame(from: panel.frame, in: bounds)
        if frame != panel.frame { panel.setFrame(frame, display: true) }
    }

    private func updateDemand() {
        let needed = started && (isHUDVisible || (inCall && settings.copilotEnabled))
        guard needed != demanding else { return }
        demanding = needed
        if needed {
            previousSessionIDs = Set(transcript.liveUtterances.map(\.id))
            transcript.beginLiveCaptionDemand()
        } else {
            transcript.endLiveCaptionDemand()
        }
    }

    func handleCallStateChanged(isActive: Bool) {
        guard isActive != inCall else { return }
        inCall = isActive
        stopInspection()
        if isActive {
            resetSession()
            startInspection()
            if settings.copilotEnabled && settings.copilotAutoPopupInCall && !isHUDVisible {
                showHUD()
            }
        }
        updateDemand()
    }

    private var userAliases: [String] {
        SelfMentionDetector.effectiveAliases(settings.userNameAliases,
                                             fallbackSelfSpeakerName: transcript.speakers.first(where: \.isSelf)?.name)
    }

    func dismissMentionBanner() {
        mentionBannerText = nil
    }

    func requestAccessibilityForSpeakers() {
        MeetingWindowInspector.promptAccessibilityPermission()
        permissionRefresh?.cancel()
        permissionRefresh = Task { [weak self] in
            for _ in 0..<20 {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                if MeetingWindowInspector.isAccessibilityTrusted() {
                    self.participantSnapshot.accessibilityAuthorized = true
                    return
                }
            }
        }
    }

    private func stopInspection(preserveCalendar: Bool = false) {
        windowInspector.stop()
        if !preserveCalendar {
            callStartedMS = nil
            latchedCalendarMeeting = nil
        }
        permissionRefresh?.cancel()
        dismissMentionBanner()
        windowSnapshot = MeetingParticipantSnapshot()
        participantSnapshot = windowSnapshot
        transcript.updateMeetingParticipantNames([])
        meetingUpdate = Task { [engine, speakerResolver, meetingUpdate] in
            await meetingUpdate?.value
            await engine.updateMeetingContext(title: nil, participants: [], userAliases: [])
            await speakerResolver.clearWindowHistory()
            await speakerResolver.invalidateCache()
        }
    }

    private func startInspection() {
        guard started, inCall, settings.copilotEnabled, let meeting = recorder.activeMeeting else {
            stopInspection()
            return
        }
        if callStartedMS == nil { callStartedMS = DayTime.nowMS() }
        let aliases = Set(userAliases)
        windowSnapshot = MeetingParticipantSnapshot(appDisplayName: meeting.app.displayName,
            accessibilityAuthorized: MeetingWindowInspector.isAccessibilityTrusted())
        mergeParticipants()
        windowInspector.start(meeting: meeting, excludedSelfNames: aliases) { [weak self] snapshot in
            guard let self, self.started, self.inCall, self.settings.copilotEnabled else { return }
            // Recorder only emits a Boolean transition. Helpers and even apps can
            // change without a gap in microphone capture.
            let current = self.recorder.activeMeeting
            if current != meeting || Set(self.userAliases) != aliases {
                self.stopInspection(preserveCalendar: current?.app == meeting.app)
                if current?.app != meeting.app { self.resetSession() }
                self.startInspection()
                return
            }
            self.windowSnapshot = snapshot
            self.mergeParticipants()
            let time = snapshot.activeSpeakerUpdatedMS ?? DayTime.nowMS()
            self.meetingUpdate = Task { [speakerResolver = self.speakerResolver, previous = self.meetingUpdate] in
                await previous?.value
                await speakerResolver.recordWindowActiveSpeaker(snapshot.activeSpeakerName, atMS: time)
            }
        }
    }

    private func calendarMeeting(in meetings: [CalendarMeeting], now: Int64) -> CalendarMeeting? {
        let start = callStartedMS ?? now
        let active = meetings.filter { $0.startMS <= now && now < $0.endMS }
        if let latched = latchedCalendarMeeting, now <= latched.endMS + 3_600_000 {
            // A scheduled successor takes over only once it actually starts.
            if let successor = active.filter({ $0.startMS > max(start, latched.startMS) })
                .max(by: { $0.startMS < $1.startMS }) {
                return successor
            }
            return meetings.first { $0.startMS == latched.startMS && $0.title == latched.title } ?? latched
        }
        if let current = active.max(by: { $0.startMS < $1.startMS }) { return current }
        // If calendar access arrived late, recover the event at call start.
        return meetings.filter {
            $0.startMS <= start + 180_000 && $0.endMS >= start - 180_000 && now <= $0.endMS + 3_600_000
        }.min {
            max(0, $0.startMS - start, start - $0.endMS) < max(0, $1.startMS - start, start - $1.endMS)
        }
    }

    private func mergedSnapshot(_ window: MeetingParticipantSnapshot, meetings: [CalendarMeeting],
                                aliases: [String], now: Int64) -> MeetingParticipantSnapshot {
        var result = window
        latchedCalendarMeeting = calendarMeeting(in: meetings, now: now)
        result.meetingTitle = window.meetingTitle ?? latchedCalendarMeeting?.title
        var seen = Set(aliases.map { $0.lowercased() })
        let candidates = window.participants + (latchedCalendarMeeting?.attendees ?? [])
        result.participants = candidates.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
        return result
    }

    private func mergeParticipants() {
        let snapshot = mergedSnapshot(windowSnapshot, meetings: transcript.todayCalendarMeetings(),
                                           aliases: userAliases, now: DayTime.nowMS())
        let changed = snapshot.meetingTitle != participantSnapshot.meetingTitle ||
            snapshot.participants != participantSnapshot.participants
        if snapshot != participantSnapshot { participantSnapshot = snapshot }
        if changed {
            transcript.updateMeetingParticipantNames(snapshot.participants)
            syncMeetingContext()
        }
    }

    private func syncMeetingContext() {
        let snapshot = participantSnapshot
        let aliases = inCall && settings.copilotEnabled ? userAliases : []
        meetingUpdate = Task { [engine, appChatEngine, meetingUpdate] in
            await meetingUpdate?.value
            await engine.updateMeetingContext(title: snapshot.meetingTitle, participants: snapshot.participants,
                                              userAliases: aliases)
            await appChatEngine.updateMeetingContext(title: snapshot.meetingTitle, participants: snapshot.participants,
                                                     userAliases: aliases)
        }
    }

    func setPeerLanguageMode(_ mode: PeerLanguageMode) {
        recorder.updateSettings { $0.selectPeerLanguageMode(mode) }
    }

    func setAutoPromptEnabled(_ enabled: Bool) {
        recorder.updateSettings { $0.autoPromptEnabled = enabled }
    }

    func setAutoTranslateEnabled(_ enabled: Bool) {
        recorder.updateSettings { $0.setAutoTranslateEnabled(enabled) }
    }

    // Order switch changes with incoming turns. The previous delivery only waits
    // for admission to the actor, never for the model to finish streaming.
    private func syncAutoPrompt() {
        let enabled = autoPromptEnabled
        if !enabled && !insight.isManualPrompt {
            archiveCurrentInsightIfNeeded()
            insight = CopilotInsightSnapshot()
            hasUnreadInsight = false
        }
        turnDelivery = Task { [engine, turnDelivery] in
            await turnDelivery?.value
            await engine.setAutoPromptEnabled(enabled)
        }
    }

    func applySettings(_ settings: AppSettings, at timeMS: Int64 = DayTime.nowMS()) {
        let old = self.settings
        self.settings = settings
        if old.peerLanguageMode != peerLanguageMode { transcript.setPeerLanguageMode(peerLanguageMode) }
        updateDemand()
        let changedProfile = activeProfileID != settings.activeWorkspaceProfileID
        activeProfileID = settings.activeWorkspaceProfileID
        if changedProfile { sessionGoal = activeProfile?.sessionGoal ?? "" }
        guard started else { return }
        let wasTranslating = old.copilotEnabled && old.llm.enabled && old.translatesPeerSpeech
        let translating = autoTranslateEnabled && settings.llm.enabled
        if wasTranslating && !translating {
            translationPausedAt = timeMS
        } else if !wasTranslating && translating {
            // If the app launched paused, don't translate the existing backlog on resume.
            let start = translationPausedAt ?? Int64.min
            if timeMS > start { translationPauses.append(start..<timeMS) }
            translationPausedAt = nil
        }
        if old.diarization.sensitivity != settings.diarization.sensitivity {
            Task { [speakerResolver] in
                await speakerResolver.updateSettings(settings.diarization.sensitivity.matcherSettings)
            }
        }
        if old.copilotEnabled != settings.copilotEnabled {
            if settings.copilotEnabled && inCall { startInspection() }
            else { stopInspection() }
        } else if inCall && settings.copilotEnabled && old.userNameAliases != settings.userNameAliases {
            stopInspection(preserveCalendar: true)
            startInspection()
        }
        if old.llm != settings.llm { cancelPendingChats() }
        let needsIndex = settings.copilotEnabled || settings.llm.enabled
        let hadIndex = old.copilotEnabled || old.llm.enabled
        if changedProfile || (activeProfile != nil && needsIndex != hadIndex) {
            rebuildWorkspace()
        } else if old.copilotEnabled != settings.copilotEnabled || old.llm.enabled != settings.llm.enabled {
            cancelTranslations()
            resetSession()
        } else {
            if old.autoPromptEnabled != settings.autoPromptEnabled { syncAutoPrompt() }
            let reconfigure = old.peerLanguageMode != peerLanguageMode || old.llm != settings.llm ||
                old.userRoleBrief != settings.userRoleBrief
            if reconfigure || old.translatesPeerSpeech != settings.translatesPeerSpeech {
                cancelTranslations()
            }
            if reconfigure { configure() }
        }
    }

    private func cancelPendingChats() {
        // Also cancel sends that are still waiting on key loading or indexing.
        appChatSend?.cancel()
        chatSend?.cancel()
        appChatSend = nil
        chatSend = nil
    }

    func selectWorkspaceProfile(_ profileID: String?) {
        guard profileID == nil || workspaceProfiles.contains(where: { $0.id == profileID }) else { return }
        if activeProfileID == profileID {
            rebuildWorkspace()
        } else {
            recorder.updateSettings { $0.activeWorkspaceProfileID = profileID }
        }
    }

    private func persist(_ profiles: [CopilotWorkspaceProfile]) -> Bool {
        do {
            try store.saveCopilotWorkspaceProfiles(profiles)
            workspaceProfiles = profiles
            notice = nil
            return true
        } catch {
            notice = "工作区保存失败，\(error.localizedDescription)"
            return false
        }
    }

    func saveWorkspaceProfile(_ profile: CopilotWorkspaceProfile) {
        var edited = profile
        edited.name = edited.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !edited.name.isEmpty else { notice = "请填写工作区名称"; return }
        edited.updatedMS = DayTime.nowMS()
        if persist([edited] + workspaceProfiles.filter { $0.id != profile.id }) {
            selectWorkspaceProfile(edited.id)
        }
    }

    func deleteWorkspaceProfile(id: String) {
        if persist(workspaceProfiles.filter { $0.id != id }), id == activeProfileID {
            selectWorkspaceProfile(nil)
        }
    }

    func quickBindWorkspaceFolder() {
        NSApp.activate(ignoringOtherApps: true)
        let picker = NSOpenPanel()
        picker.canChooseDirectories = true
        picker.canChooseFiles = false
        picker.allowsMultipleSelection = true
        picker.prompt = "关联工作区"
        picker.sharingType = .none
        picker.level = NSWindow.Level(rawValue: max(NSWindow.Level.modalPanel.rawValue, NSWindow.Level.floating.rawValue + 1))
        guard picker.runModal() == .OK else { return }
        let paths = Array(NSOrderedSet(array: picker.urls.map(\.path)).compactMap { $0 as? String })
        guard !paths.isEmpty else { return }
        if let existing = workspaceProfiles.first(where: { Set($0.folderPaths) == Set(paths) }) {
            selectWorkspaceProfile(existing.id)
            return
        }
        let name = picker.urls.first?.lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        saveWorkspaceProfile(CopilotWorkspaceProfile(
            name: (name?.isEmpty == false ? name! : "工作区"),
            folderPaths: paths
        ))
    }

    func recentMeetings() async -> [ConversationSummaryRecord] {
        await Task.detached(priority: .utility) { [store] in
            (try? store.recentConversationSummaries(limitDays: 90)) ?? []
        }.value
    }

    // MARK: - Cloud Docs (Feishu / Tencent Docs) & Pre-Meeting Invite Prep

    func refreshCloudDocsState() {
        Task { [weak self, cloudDocs] in
            let config = await cloudDocs.configuration()
            let records = await cloudDocs.allCachedRecords()
            let cli = await cloudDocs.feishu.probeLarkCLI(forceRefresh: true)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.cloudDocsConfig = config
                self.cachedCloudDocs = records
                self.larkCLIStatus = cli
            }
        }
    }

    func refreshUpcomingCalendarMeeting() {
        let upcoming = calendarContext.upcomingOrActiveMeeting(lookaheadMinutes: 25)
        upcomingCalendarMeeting = upcoming
    }

    private func startBackgroundMaintenance() {
        backgroundMaintenanceTask?.cancel()
        backgroundMaintenanceTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(12))
            while !Task.isCancelled {
                await self?.performPeriodicMaintenance()
                do { try await Task.sleep(for: .seconds(300)) } catch { return }
            }
        }
    }

    private func performPeriodicMaintenance() async {
        guard started else { return }
        let synced = await cloudDocs.syncDueSubscriptions()
        if synced > 0 {
            let records = await cloudDocs.allCachedRecords()
            let config = await cloudDocs.configuration()
            cachedCloudDocs = records
            cloudDocsConfig = config
            if !inCall { rebuildWorkspace() }
        }
        refreshUpcomingCalendarMeeting()
        guard let meeting = upcomingCalendarMeeting, !inCall, !isPreparingMeeting else { return }
        let key = "\(meeting.startMS)#\(meeting.title)"
        guard !autoPreparedCalendarKeys.contains(key) else { return }
        let hasAgendaOrDocs = !meeting.notes.isEmpty || !meeting.attendees.isEmpty || !CloudDocURLParser.extractLinks(from: meeting.notes).isEmpty
        guard hasAgendaOrDocs else { return }
        autoPreparedCalendarKeys.insert(key)
        await runMeetingPrepAsync(inviteText: meeting.notes, calendarMeeting: meeting)
    }

    func saveCloudDocsSettings(
        preferLocalLarkCLI: Bool? = nil,
        feishuBrand: String? = nil,
        feishuAppID: String? = nil,
        feishuAppSecret: String? = nil,
        feishuManualToken: String? = nil,
        tencentEndpoint: String? = nil,
        tencentToken: String? = nil
    ) {
        var next = cloudDocsConfig
        if let preferLocalLarkCLI { next.preferLocalLarkCLI = preferLocalLarkCLI }
        if let feishuBrand { next.feishuBrand = feishuBrand }
        if let feishuAppID { next.feishuAppID = feishuAppID.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let tencentEndpoint {
            let clean = tencentEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
            next.tencentMCPEndpoint = clean.isEmpty ? CloudDocsConfiguration.defaultTencentMCPEndpoint : clean
        }
        cloudDocsConfig = next
        Task { [weak self, cloudDocs] in
            if let feishuAppSecret {
                let trimmed = feishuAppSecret.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty { KeychainSecret.delete(account: CloudDocsConfiguration.feishuAppSecretKeychainAccount) }
                else { _ = KeychainSecret.save(trimmed, account: CloudDocsConfiguration.feishuAppSecretKeychainAccount) }
            }
            if let feishuManualToken {
                let trimmed = feishuManualToken.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty { KeychainSecret.delete(account: CloudDocsConfiguration.feishuOAuthTokenKeychainAccount) }
                else { _ = KeychainSecret.save(trimmed, account: CloudDocsConfiguration.feishuOAuthTokenKeychainAccount) }
            }
            if let tencentToken {
                let trimmed = tencentToken.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty { KeychainSecret.delete(account: CloudDocsConfiguration.tencentDocsTokenKeychainAccount) }
                else { _ = KeychainSecret.save(trimmed, account: CloudDocsConfiguration.tencentDocsTokenKeychainAccount) }
            }
            try? await cloudDocs.saveConfiguration(next)
            await MainActor.run { [weak self] in
                self?.cloudDocsNotice = "云文档连接设置已保存"
            }
        }
    }

    func startFeishuBrowserOAuth(appID: String, appSecret: String, brand: String) {
        saveCloudDocsSettings(feishuBrand: brand, feishuAppID: appID, feishuAppSecret: appSecret)
        isSyncingCloudDocs = true
        cloudDocsNotice = "正在打开浏览器进行飞书 OAuth 授权…"
        Task { [weak self, cloudDocs] in
            do {
                _ = try await cloudDocs.feishu.authorizeInBrowser(appID: appID, appSecret: appSecret, brand: brand)
                await MainActor.run { [weak self] in
                    self?.isSyncingCloudDocs = false
                    self?.cloudDocsNotice = "飞书 OAuth 授权成功，已保存至本机钥匙串"
                }
            } catch {
                await MainActor.run { [weak self] in
                    self?.isSyncingCloudDocs = false
                    self?.cloudDocsNotice = "飞书授权失败：\(error.localizedDescription)"
                }
            }
        }
    }

    func testTencentDocsConnection(tokenOverride: String? = nil, endpoint: String? = nil) async -> (ok: Bool, message: String) {
        let ep = endpoint ?? cloudDocsConfig.tencentMCPEndpoint
        do {
            let tools = try await cloudDocs.tencent.testConnection(endpoint: ep, tokenOverride: tokenOverride)
            return (true, "腾讯文档连接成功（已发现 \(tools.count) 个 MCP 工具）")
        } catch {
            return (false, error.localizedDescription)
        }
    }

    func pullCloudDocs(fromText rawText: String) {
        let links = CloudDocURLParser.extractLinks(from: rawText)
        guard !links.isEmpty else {
            cloudDocsNotice = "未识别到飞书文档（feishu.cn / larksuite.com）或腾讯文档（docs.qq.com）链接"
            return
        }
        isSyncingCloudDocs = true
        cloudDocsNotice = "正在拉取 \(links.count) 篇云文档…"
        let profileID = activeProfileID
        Task { [weak self, cloudDocs] in
            let result = await cloudDocs.pullLinks(in: rawText, profileID: profileID)
            let records = await cloudDocs.allCachedRecords()
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.isSyncingCloudDocs = false
                self.cachedCloudDocs = records
                if result.errors.isEmpty {
                    let titles = result.pulled.map(\.title).prefix(3).joined(separator: "、")
                    self.cloudDocsNotice = "已拉取 \(result.pulled.count) 篇：\(titles)"
                } else {
                    self.cloudDocsNotice = "成功 \(result.pulled.count) 篇；失败：\(result.errors.first ?? "")"
                }
                if !result.pulled.isEmpty { self.rebuildWorkspace() }
            }
        }
    }

    func browseFeishuWikiSpaces() async throws -> [FeishuRemoteSpace] {
        try await cloudDocs.feishu.listWikiSpaces(config: cloudDocsConfig)
    }

    func browseTencentSpaceNodes(nodeID: String = "") async throws -> [TencentDocRemoteItem] {
        try await cloudDocs.tencent.listSpaceNodes(nodeID: nodeID, endpoint: cloudDocsConfig.tencentMCPEndpoint)
    }

    func addCloudDocSubscription(_ sub: CloudDocSubscription, syncImmediately: Bool = true) {
        var next = cloudDocsConfig
        next.subscriptions.removeAll { $0.platform == sub.platform && $0.kind == sub.kind && $0.targetIDOrURL == sub.targetIDOrURL }
        next.subscriptions.insert(sub, at: 0)
        cloudDocsConfig = next
        Task { [weak self, cloudDocs] in
            try? await cloudDocs.saveConfiguration(next)
            if syncImmediately {
                await self?.syncCloudDocSubscriptionAsync(id: sub.id)
            }
        }
    }

    func syncCloudDocSubscription(id: String) {
        Task { [weak self] in
            await self?.syncCloudDocSubscriptionAsync(id: id)
        }
    }

    private func syncCloudDocSubscriptionAsync(id: String) async {
        isSyncingCloudDocs = true
        cloudDocsNotice = "正在增量同步云文档…"
        do {
            let count = try await cloudDocs.syncSubscription(id: id)
            let records = await cloudDocs.allCachedRecords()
            let config = await cloudDocs.configuration()
            cachedCloudDocs = records
            cloudDocsConfig = config
            isSyncingCloudDocs = false
            cloudDocsNotice = "同步完成，共缓存 \(count) 篇文档"
            rebuildWorkspace()
        } catch {
            let config = await cloudDocs.configuration()
            cloudDocsConfig = config
            isSyncingCloudDocs = false
            cloudDocsNotice = "同步失败：\(error.localizedDescription)"
        }
    }

    func removeCloudDocSubscription(id: String) {
        var next = cloudDocsConfig
        next.subscriptions.removeAll { $0.id == id }
        cloudDocsConfig = next
        Task { [cloudDocs] in
            try? await cloudDocs.saveConfiguration(next)
        }
    }

    func removeCachedCloudDoc(id: String) {
        Task { [weak self, cloudDocs] in
            await cloudDocs.removeCachedRecord(id: id)
            let records = await cloudDocs.allCachedRecords()
            await MainActor.run { [weak self] in
                self?.cachedCloudDocs = records
                self?.rebuildWorkspace()
            }
        }
    }

    func openCloudDocsCacheInFinder() {
        Task { [cloudDocs] in
            let url = await cloudDocs.cacheDirectoryURL()
            try? StorageLayout.ensureDirectory(url)
            await MainActor.run {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
        }
    }

    func runMeetingPrep(inviteText: String, calendarMeeting: CalendarMeeting? = nil) {
        Task { [weak self] in
            await self?.runMeetingPrepAsync(inviteText: inviteText, calendarMeeting: calendarMeeting)
        }
    }

    private func runMeetingPrepAsync(inviteText: String, calendarMeeting: CalendarMeeting?) async {
        guard !isPreparingMeeting else { return }
        isPreparingMeeting = true
        prepStatusMessage = "正在解析会议邀请并拉取关联飞书 / 腾讯文档…"
        let currentProfile = activeProfile
        let llmSettings = settings.llm
        let key = apiKey ?? KeychainSecret.load(account: LLMClient.keychainAccount)

        let outcome = await MeetingPrepService.prepare(
            inviteText: inviteText,
            calendarTitle: calendarMeeting?.title,
            calendarAttendees: calendarMeeting?.attendees ?? [],
            calendarNotes: calendarMeeting?.notes,
            profile: currentProfile,
            workspaceIndexer: index,
            store: store,
            cloudDocs: cloudDocs,
            settings: llmSettings,
            apiKey: key
        )

        let records = await cloudDocs.allCachedRecords()
        cachedCloudDocs = records
        activePrepOutcome = outcome
        isPreparingMeeting = false

        var summaryBits: [String] = []
        if !outcome.pulledDocs.isEmpty { summaryBits.append("拉取 \(outcome.pulledDocs.count) 篇云文档") }
        if outcome.matchedMeetingsCount > 0 { summaryBits.append("命中 \(outcome.matchedMeetingsCount) 场历史会议") }
        if !outcome.matchedCodeCitations.isEmpty { summaryBits.append("\(outcome.matchedCodeCitations.count) 处代码锚点") }
        if !outcome.pullErrors.isEmpty { summaryBits.append("部分拉取失败：\(outcome.pullErrors[0])") }
        prepStatusMessage = summaryBits.isEmpty ? "备战速查卡已就绪" : "已备战：\(summaryBits.joined(separator: " · "))"

        // Persist onto active profile (or create a clean meeting-prep profile) and refresh WorkspaceBrief.
        if var profile = currentProfile {
            profile.meetingInviteText = inviteText
            profile.preparedCheatSheet = outcome.cheatSheetMarkdown
            profile.preparedGlossary = outcome.glossaryTerms
            profile.preparedSynonyms = outcome.oralToCodeSynonyms
            profile.preparedUpdatedMS = outcome.generatedAtMS
            saveWorkspaceProfile(profile)
        } else {
            let created = CopilotWorkspaceProfile(
                name: outcome.title.isEmpty ? "会前备战" : String(outcome.title.prefix(32)),
                folderPaths: [],
                sessionGoal: String(inviteText.prefix(240)),
                meetingInviteText: inviteText,
                preparedCheatSheet: outcome.cheatSheetMarkdown,
                preparedGlossary: outcome.glossaryTerms,
                preparedSynonyms: outcome.oralToCodeSynonyms,
                preparedUpdatedMS: outcome.generatedAtMS
            )
            saveWorkspaceProfile(created)
        }
    }

    private func rebuildWorkspace() {
        guard started else {
            sessionGoal = activeProfile?.sessionGoal ?? ""
            return
        }
        let preserveLive = inCall || isRecording || !liveTurns.isEmpty
        indexing?.cancel()
        indexingGeneration &+= 1
        let gen = indexingGeneration
        if !preserveLive { cancelTranslations() }
        let profile = activeProfile
        sessionGoal = profile?.sessionGoal ?? ""
        activeBrief = nil
        let wantsIndexing = settings.copilotEnabled || settings.llm.enabled
        isIndexingWorkspace = wantsIndexing && profile != nil
        // An old detached build may still publish its snapshot after cancellation.
        // Keep it and any tool results in chat history out of the new workspace.
        index = WorkspaceIndexer()
        retireAppChat()
        appChatEngine = MeetingCopilotEngine(workspaceIndexer: index, store: store, cloudDocs: cloudDocs)
        appChatMessages = []
        appChatNotice = nil
        dismissAppChatSource()
        previewedMeetingHit = nil
        resetSession(preserveLiveTranscript: preserveLive)
        let role = settings.userRoleBrief
        indexing = Task.detached(priority: .utility) { [weak self, index, store, cloudDocs] in
            let cloudRoots = await cloudDocs.activeCacheRoots()
            let effectiveProfile = profile ?? (cloudRoots.isEmpty ? nil : CopilotWorkspaceProfile(
                id: "wp_clouddocs_auto",
                name: "云文档知识库",
                folderPaths: []
            ))
            guard wantsIndexing, let effectiveProfile else {
                await MainActor.run { [weak self] in
                    guard let self, self.indexingGeneration == gen else { return }
                    self.isIndexingWorkspace = false
                }
                return
            }
            let pins = effectiveProfile.pinnedMeetingKeys
            let goal = effectiveProfile.sessionGoal.trimmingCharacters(in: .whitespacesAndNewlines)
            // Warm the segment cache even without a goal. Never add unrelated results
            // from the warm-up query to the model's workspace context.
            let warmOnly = goal.isEmpty && pins.isEmpty
            let history = try? store.rankRelevantHistory(query: warmOnly ? "会议" : goal, pinnedMeetingKeys: pins)
            guard !Task.isCancelled else { return }
            let brief = index.index(
                profile: effectiveProfile,
                historicalHits: warmOnly ? [] : history ?? [],
                userRoleBrief: role,
                extraFolderPaths: cloudRoots
            )
            await MainActor.run { [weak self] in
                guard let self, !Task.isCancelled, self.indexingGeneration == gen else { return }
                self.activeBrief = brief
                self.isIndexingWorkspace = false
                self.configure()
            }
        }
    }

    private func retireEngine() {
        chatSend?.cancel()
        chatClear?.cancel()
        chatSend = nil
        chatClear = nil
        Task { [engine] in
            await engine.setOnSnapshotUpdate(nil)
            await engine.setOnChatUpdate(nil)
            await engine.resetSession()
        }
    }

    private func resetSession(preserveLiveTranscript: Bool = false) {
        if !preserveLiveTranscript {
            // SpeechAnalyzer timestamps can lag wall time after silence suppression.
            // Exclude already displayed utterances by identity, not by the current clock.
            previousSessionIDs = Set(transcript.liveUtterances.map(\.id))
            latestRawLines = []
            seen.removeAll()
            clearSpeakerTasks()
            liveTurns = []
            insightHistory = []
            for task in translations.values { task.cancel() }
            translations.removeAll()
        } else {
            archiveCurrentInsightIfNeeded()
            turnDelivery?.cancel()
            turnDelivery = nil
        }
        sourcePreview = nil
        chatMessages = []
        chatInputText = ""
        hasUnreadInsight = false
        insight = CopilotInsightSnapshot()
        resizeHUD()
        retireEngine()
        engine = MeetingCopilotEngine(workspaceIndexer: index, store: store, cloudDocs: cloudDocs)
        syncAutoPrompt()
        syncMeetingContext()
        configure()
        if preserveLiveTranscript {
            let aliases = userAliases
            for line in latestRawLines where line.isFinal {
                enqueueTurn(annotatedTurn(line, aliases: aliases))
            }
        }
    }

    /// Keychain writes do not change AppSettings. Keep the meeting context, but
    /// discard work authenticated with the previous key and resume unfinished chunks.
    func refreshLLMConfiguration() {
        let pendingChunks = chunks.keys.sorted()
        apiKey = nil
        cancelPendingChats()
        cancelTranslations()
        configure()
        guard started, settings.copilotEnabled else { return }
        for id in pendingChunks { translateChunk(id) }
    }

    private func configure() {
        configuration?.cancel()
        let llm = settings.llm
        guard started else {
            apiKey = nil
            return
        }
        configuration = Task { [weak self, engine, appChatEngine, loadLLMKey] in
            let key = await Task.detached(priority: .utility) {
                llm.enabled && llm.requiresAPIKey ? loadLLMKey() : nil
            }.value
            guard let self, !Task.isCancelled else { return }
            self.apiKey = key
            let pins = self.activeProfile?.pinnedMeetingKeys ?? []
            await engine.configure(
                brief: self.activeBrief, userRoleBrief: self.settings.userRoleBrief,
                peerLanguageMode: self.peerLanguageMode, settings: llm, apiKey: key,
                pinnedMeetingKeys: pins
            )
            await engine.setOnSnapshotUpdate { [weak self, weak engine] value in
                DispatchQueue.main.async { [weak self, weak engine] in
                    guard let self, self.started, self.engine === engine else { return }
                    self.receiveInsight(value)
                }
            }
            await engine.setOnChatUpdate { [weak self, weak engine] messages in
                DispatchQueue.main.async { [weak self, weak engine] in
                    guard let self, self.started, self.engine === engine else { return }
                    #if EARPIECE_HUD_TESTS
                    if messages.last?.isStreaming == true { self.sawStreamingChat = true }
                    #endif
                    self.chatMessages = messages
                }
            }
            await engine.setOnTodosChanged { [weak self] in
                DispatchQueue.main.async { [weak self] in
                    self?.transcript.reload()
                }
            }
            guard !Task.isCancelled, self.appChatEngine === appChatEngine else { return }
            await appChatEngine.configure(
                brief: self.activeBrief, userRoleBrief: self.settings.userRoleBrief,
                peerLanguageMode: self.peerLanguageMode, settings: llm, apiKey: key,
                pinnedMeetingKeys: pins
            )
            await appChatEngine.setFocusedMeeting(self.focusedMeeting)
            await appChatEngine.setOnChatUpdate { [weak self, weak appChatEngine] messages in
                DispatchQueue.main.async { [weak self, weak appChatEngine] in
                    guard let self, self.started, self.appChatEngine === appChatEngine else { return }
                    self.appChatMessages = messages
                }
            }
            await appChatEngine.setOnTodosChanged { [weak self] in
                DispatchQueue.main.async { [weak self] in
                    self?.transcript.reload()
                }
            }
        }
    }

    private var ready: Bool {
        var llm = settings.llm
        llm.model = llm.effectiveCopilotModel
        return settings.copilotEnabled && llm.isReady(apiKey: apiKey)
    }

    private static func hasSubstantiveContent(_ snapshot: CopilotInsightSnapshot) -> Bool {
        !snapshot.focus.isEmpty || !snapshot.subtext.isEmpty || !snapshot.replies.isEmpty ||
            snapshot.evidence != nil || !snapshot.interjectionCue.isEmpty
    }

    private func archiveCurrentInsightIfNeeded() {
        guard hasActiveInsight else { return }
        var archived = insight
        archived.isStreaming = false
        archived.activeSearchStatus = ""
        if let latest = insightHistory.first,
           latest.snapshot.focus == archived.focus,
           latest.snapshot.subtext == archived.subtext,
           latest.snapshot.replies == archived.replies,
           latest.snapshot.evidence == archived.evidence {
            return
        }
        let ts = archived.lastUpdatedMS > 0 ? archived.lastUpdatedMS : DayTime.nowMS()
        insightHistory.insert(ArchivedInsight(id: UUID(), timestampMS: ts, snapshot: archived), at: 0)
        if insightHistory.count > 20 {
            insightHistory.removeLast(insightHistory.count - 20)
        }
    }

    func clearInsightHistory() {
        insightHistory = []
    }

    private func receiveInsight(_ value: CopilotInsightSnapshot) {
        guard autoPromptEnabled || value.isManualPrompt || value == CopilotInsightSnapshot() else { return }
        if hasActiveInsight {
            let incomingHasContent = Self.hasSubstantiveContent(value)
            let replacedFinished = !insight.isStreaming && incomingHasContent &&
                value.lastUpdatedMS != insight.lastUpdatedMS && !value.focus.hasPrefix(insight.focus)
            if !incomingHasContent || replacedFinished {
                archiveCurrentInsightIfNeeded()
            }
        }
        insight = value
        if activeTab == .chat && (!value.focus.isEmpty || !value.replies.isEmpty) { hasUnreadInsight = true }
    }

    func setFocusedMeeting(_ meeting: MeetingCopilotEngine.FocusedMeetingBrief?) {
        focusedMeeting = meeting
        Task { [appChatEngine] in
            await appChatEngine.setFocusedMeeting(meeting)
        }
    }

    func sendAppChatMessage(_ preset: String? = nil) {
        let question = (preset ?? appChatInputText).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty else { return }
        guard settings.llm.enabled else {
            appChatNotice = "请先在「备战与设置」中开启并配置 AI 模型"
            return
        }
        if preset == nil { appChatInputText = "" }
        appChatSend?.cancel()
        appChatSend = Task { [weak self, appChatEngine, appChatClear] in
            await appChatClear?.value
            await self?.indexing?.value
            await self?.meetingUpdate?.value
            await self?.configuration?.value
            guard let self, !Task.isCancelled, self.started, self.settings.llm.enabled,
                  self.appChatEngine === appChatEngine else { return }
            self.appChatNotice = nil
            await appChatEngine.sendChatMessage(question)
        }
    }

    func stopAppChat() {
        appChatSend?.cancel()
        appChatSend = nil
        Task { [appChatEngine] in
            await appChatEngine.stopChat()
        }
    }

    func clearAppChat() {
        appChatSend?.cancel()
        appChatMessages = []
        appChatNotice = nil
        appChatClear = Task { [appChatEngine, appChatClear] in
            await appChatClear?.value
            await appChatEngine.clearChat()
        }
    }

    func dismissAppChatSource() {
        appChatSourcePreview = nil
        appChatPreviewedMeetingHit = nil
    }

    @discardableResult
    func openAppChatCitation(_ citation: String, query: String) -> Task<Void, Never> {
        let pins = activeProfile?.pinnedMeetingKeys ?? []
        return Task { [weak self, store, index, appChatEngine] in
            let result = await Task.detached(priority: .userInitiated) {
                Self.resolveCitationPayload(citation, query: query, pins: pins, index: index, store: store)
            }.value
            guard let self, self.started, self.appChatEngine === appChatEngine else { return }
            self.appChatSourcePreview = result.0
            self.appChatPreviewedMeetingHit = result.1
            if result.0 == nil {
                self.appChatNotice = "出处已变化，请重新查证"
            }
        }
    }

    func submitLookupQuery(_ query: String) { sendChatMessage(query) }

    func sendChatMessage(_ preset: String? = nil) {
        let question = (preset ?? chatInputText).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty else { return }
        selectTab(.chat)
        guard settings.llm.enabled else {
            notice = "请先在「备战与设置」中开启并配置 AI 模型"
            return
        }
        if preset == nil { chatInputText = "" }
        chatSend?.cancel()
        chatSend = Task { [weak self, engine, chatClear] in
            await chatClear?.value
            await self?.indexing?.value
            await self?.meetingUpdate?.value
            await self?.configuration?.value
            await self?.turnDelivery?.value
            guard let self, !Task.isCancelled, self.started, self.settings.llm.enabled,
                  self.engine === engine else { return }
            self.notice = nil
            await engine.sendChatMessage(question)
        }
    }

    func stopChat() {
        chatSend?.cancel()
        chatSend = nil
        Task { [engine] in
            await engine.stopChat()
        }
    }

    func clearChat() {
        chatSend?.cancel()
        chatMessages = []
        chatClear = Task { [engine, chatClear] in
            await chatClear?.value
            await engine.clearChat()
        }
        resizeHUD()
    }

    func suggestReply(to line: CopilotTurn) {
        selectTab(.teleprompter)
        Task { [weak self, engine] in
            await self?.indexing?.value
            await self?.meetingUpdate?.value
            await self?.configuration?.value
            await self?.turnDelivery?.value
            guard let self, self.started, self.engine === engine else { return }
            guard self.ready else { self.notice = "请在设置中启用副驾并配置 AI 模型"; return }
            self.notice = nil
            await engine.manualLookupOrAsk("针对这句发言，我该怎么回应？「\(line.text.prefix(720))」")
        }
    }

    private func receive(_ finalized: [LiveUtterance], _ volatile: LiveUtterance?) {
        guard demanding else { return }
        let drafts = transcript.live.drafts
        let lines = (finalized + (drafts.isEmpty ? (volatile.map { [$0] } ?? []) : drafts))
            .filter { !previousSessionIDs.contains($0.id) }.sorted { $0.startMS < $1.startMS }
        let ids = Set(lines.map(\.id))
        seen.formIntersection(ids)
        for id in translations.keys where !ids.contains(id) {
            translations.removeValue(forKey: id)?.cancel()
        }
        let aliases = userAliases
        resolvedSpeakerByUtteranceID = resolvedSpeakerByUtteranceID.filter { ids.contains($0.key) }
        latestRawLines = lines
        rebuildDisplayLiveTurns(aliases: aliases)
        guard settings.copilotEnabled else { return }
        if autoTranslateEnabled && settings.llm.enabled {
            for line in lines where line.track != .me && line.translatedText == nil &&
                !seen.contains(line.id) && translations[line.id] == nil &&
                !overlapsTranslationPause(start: line.startMS, end: line.endMS) {
                translateLive(line)
            }
        }
        for line in lines where !line.isFinal || seen.insert(line.id).inserted {
            if line.track == .me {
                if line.isFinal { dismissMentionBanner() }
            } else {
                // Draft revisions have new UUIDs. Don't reopen a dismissed reminder
                // while the same phrase is being revised or finalized.
                if let alias = SelfMentionDetector.mentionsSelf(in: line.text, aliases: aliases),
                   draftMentions[line.track] != line.startMS {
                    mentionBannerText = "👋 点到你了（\(alias)）：\(line.text.prefix(40))"
                    draftMentions[line.track] = line.startMS
                }
                if line.isFinal { draftMentions[line.track] = nil }
            }
            if !line.isFinal && line.track != .me {
                let nowMS = DayTime.nowMS()
                if line.text.count >= 12 && nowMS - lastDraftPrewarmMS >= 800 {
                    lastDraftPrewarmMS = nowMS
                    let draftQuery = String(line.text.suffix(120))
                    let idx = index
                    Task.detached(priority: .utility) {
                        _ = idx.search(query: draftQuery, limit: 2, deadline: .now() + .milliseconds(15))
                    }
                }
            }
            guard line.isFinal else { continue }
            let turn = annotatedTurn(line, aliases: aliases)
            enqueueTurn(turn)
            if line.track != .me { resolveSpeaker(line, turn: turn) }
        }
    }

    // Serialize entry into the engine, not the entire streamed response. The
    // actor appends the turn before its first suspension in ingestTurn.
    private func enqueueTurn(_ turn: CopilotTurn) {
        turnDelivery = Task { [weak self, engine, turnDelivery, meetingUpdate, configuration] in
            await turnDelivery?.value
            await meetingUpdate?.value
            await configuration?.value
            guard let self, self.started, self.engine === engine, !Task.isCancelled else { return }
            await withCheckedContinuation { entered in
                Task { await Self.ingest(turn, into: engine, entered: entered) }
            }
            #if EARPIECE_HUD_TESTS
            self.deliveredTurns.append(turn)
            #endif
        }
    }

    private static func ingest(_ turn: CopilotTurn, into engine: isolated MeetingCopilotEngine,
                               entered: CheckedContinuation<Void, Never>) async {
        entered.resume()
        await engine.ingestTurn(turn)
    }

    private func rebuildDisplayLiveTurns(aliases: [String]) {
        let rawTurns = latestRawLines.map { annotatedTurn($0, aliases: aliases) }
        liveTurns = Array(
            TranscriptTurnGrouper.coalesceCopilotTurns(rawTurns, maxPauseMS: 4_500, maxChars: 200)
                .suffix(10)
        )
    }

    private func annotatedTurn(_ line: LiveUtterance, aliases: [String]) -> CopilotTurn {
        var turn = Self.turn(line)
        if let speaker = resolvedSpeakerByUtteranceID[line.id] {
            turn.speakerName = speaker.name
            turn.speakerOrigin = speaker.origin
        }
        if line.track != .me {
            turn.mentionsMe = SelfMentionDetector.mentionsSelf(in: line.text, aliases: aliases) != nil
        }
        return turn
    }

    private func clearSpeakerTasks() {
        turnDelivery?.cancel()
        turnDelivery = nil
        for task in speakerResolutionTasks.values { task.cancel() }
        speakerResolutionTasks.removeAll()
        resolvedSpeakerByUtteranceID.removeAll()
        draftMentions.removeAll()
        dismissMentionBanner()
    }

    private func shouldAutoLearn(_ line: LiveUtterance) -> Bool {
        settings.autoLearnMeetingVoiceprints && line.track == .peer
    }

    private func resolveSpeaker(_ line: LiveUtterance, turn: CopilotTurn) {
        let samples = transcript.liveAudioSamples16k(track: line.track, from: line.startMS, to: line.endMS)
        let participants = participantSnapshot.participants
        let autoLearn = shouldAutoLearn(line)
        speakerResolutionTasks[line.id] = Task { [weak self, engine, speakerResolver, meetingUpdate] in
            await meetingUpdate?.value
            guard !Task.isCancelled else { return }
            let result = await speakerResolver.resolvePeerSpeaker(
                startMS: line.startMS, endMS: line.endMS, samples16k: samples,
                activeParticipants: participants, autoLearn: autoLearn
            )
            guard let self, !Task.isCancelled, self.started, self.engine === engine else { return }
            self.speakerResolutionTasks[line.id] = nil
            guard let result else { return }
            if result.newlyEnrolledSpeaker { self.transcript.refreshSpeakersFromStore() }
            guard self.seen.contains(line.id) else { return }
            self.resolvedSpeakerByUtteranceID[line.id] = (result.name, result.origin)
            self.transcript.updateLiveSpeaker(utteranceID: line.id, name: result.name, origin: result.origin)
            // An evicted ID would be interpreted as a new turn by the engine.
            guard self.latestRawLines.contains(where: { $0.id == line.id }) else { return }
            self.rebuildDisplayLiveTurns(aliases: self.userAliases)
            var updated = turn
            updated.speakerName = result.name
            updated.speakerOrigin = result.origin
            self.enqueueTurn(updated)
        }
    }

    static func turn(_ line: LiveUtterance) -> CopilotTurn {
        CopilotTurn(id: line.id.uuidString, startMS: line.startMS, endMS: max(line.startMS, line.endMS),
                    role: line.track == .me ? .me : line.track == .peer ? .peer : .mixed,
                    text: line.text, translatedText: line.translatedText, isFinal: line.isFinal,
                    speakerName: line.speakerName, speakerOrigin: line.speakerOrigin)
    }

    private func overlapsTranslationPause(start: Int64, end: Int64) -> Bool {
        translationPauses.contains { pause in
            pause.contains(start) || (start < pause.lowerBound && end > pause.lowerBound)
        }
    }

    private func cancelTranslations() {
        for task in translations.values { task.cancel() }
        for task in chunks.values { task.cancel() }
        translations.removeAll()
        chunks.removeAll()
        lastChunk = nil
        Task { [translator] in await translator.clearCache() }
        translator = LiveTranslationService()
    }

    private func translateLive(_ line: LiveUtterance) {
        translations[line.id] = Task { [weak self, translator] in
            // Volatile results get a new UUID on each revision. Wait for a short pause.
            if !line.isFinal {
                do { try await Task.sleep(for: .milliseconds(650)) } catch { return }
            }
            await self?.configuration?.value
            guard let self, !Task.isCancelled else { return }
            defer { if !Task.isCancelled { self.translations[line.id] = nil } }
            guard self.ready, self.autoTranslateEnabled else { return }
            let (stream, continuation) = AsyncStream.makeStream(of: String.self)
            let reader = Task {
                var partial = ""
                for await delta in stream {
                    partial += delta
                    guard self.translator === translator else { break }
                    self.displayTranslation(partial, for: line)
                }
            }
            let result = await translator.translateIfNeeded(
                line.text, glossary: self.activeBrief?.glossaryTerms ?? [],
                settings: self.settings.llm, apiKey: self.apiKey,
                force: self.peerLanguageMode == .english && line.track == .peer,
                onPartial: { continuation.yield($0) }
            )
            continuation.finish()
            await reader.value
            guard !Task.isCancelled else { return }
            self.displayTranslation(result ?? "", for: line)
        }
    }

    private func displayTranslation(_ text: String, for line: LiveUtterance) {
        guard autoTranslateEnabled, translations[line.id] != nil else { return }
        transcript.updateLiveTranslation(utteranceID: line.id, translatedText: text)
        if let i = liveTurns.firstIndex(where: { $0.id == line.id.uuidString }) {
            liveTurns[i].translatedText = text.isEmpty ? nil : text
        }
    }

    private func translateChunk(_ id: Int64) {
        guard autoTranslateEnabled, settings.llm.enabled, chunks[id] == nil else { return }
        // A backlog of sealed chunks must not compete with live translation.
        let task = Task(priority: .utility) { [weak self, store, translator, lastChunk] in
            await lastChunk?.value
            await self?.configuration?.value
            guard let self, !Task.isCancelled else { return }
            defer { if !Task.isCancelled { self.chunks[id] = nil } }
            guard self.ready, self.autoTranslateEnabled else { return }
            let lines = await Task.detached(priority: .utility) {
                (try? store.segments(chunkID: id, includeMerged: false)) ?? []
            }.value
            for line in lines where line.speakerID != "spk_self" && line.speakerLabel != "我" &&
                line.mergedIntoID != SegmentRecord.suppressedCrosstalkSentinelID && line.translatedText == nil {
                guard !Task.isCancelled else { return }
                guard !self.overlapsTranslationPause(start: line.startMS, end: line.endMS) else { continue }
                if let result = await translator.translateIfNeeded(
                    line.displayText, glossary: self.activeBrief?.glossaryTerms ?? [],
                    settings: self.settings.llm, apiKey: self.apiKey, force: self.peerLanguageMode == .english
                ), !Task.isCancelled {
                    self.transcript.persistSegmentTranslation(segmentID: line.id, translatedText: result, day: line.day)
                }
            }
        }
        chunks[id] = task
        lastChunk = task
    }

    func dismissSource() {
        sourcePreview = nil
        previewedMeetingHit = nil
    }

    private nonisolated static func resolveCitationPayload(
        _ citation: String,
        query: String,
        pins: [String],
        index: WorkspaceIndexer,
        store: Store
    ) -> (SourcePreview?, HistoricalMeetingHit?) {
        if let resolved = index.resolveCitation(citation) {
            let passage = index.readFileWindow(absolutePath: resolved.url.path, aroundLine: resolved.line)
            let remote = CloudDocsSyncManager.extractSourceURL(fromCachedFile: resolved.url)
            return (SourcePreview(title: citation, text: passage ?? "（无法读取文件片段）",
                                  file: passage == nil ? nil : resolved.url, remoteURL: remote), nil)
        }
        if let hit = index.search(query: query, limit: 10).first(where: { $0.citation == citation }) {
            let chunk = hit.chunk
            let passage = index.readFileWindow(absolutePath: chunk.absolutePath, aroundLine: chunk.startLine)
            let fileURL = URL(fileURLWithPath: chunk.absolutePath)
            let remote = CloudDocsSyncManager.extractSourceURL(fromCachedFile: fileURL)
            return (SourcePreview(title: citation, text: passage ?? chunk.snippet,
                                  file: passage == nil ? nil : fileURL, remoteURL: remote), nil)
        }
        let history = try? store.rankRelevantHistory(query: query, pinnedMeetingKeys: pins)
        if let meeting = history?.first(where: { $0.citation == citation }) {
            return (SourcePreview(title: citation, text: meeting.snippet, file: nil), meeting)
        }
        // Match meeting citations generated by `search_meetings` / `read_meeting` ("YYYY-MM-DD HH:MM:SS Title").
        let parts = citation.split(separator: " ", maxSplits: 2)
        if parts.count >= 2, parts[0].count == 10 {
            let day = String(parts[0])
            let clock = String(parts[1])
            if let summaries = try? store.conversationSummaries(onDay: day),
               let match = summaries.first(where: { DayTime.clockString(forMS: $0.conversationStartMS) == clock })
                ?? (parts.count == 3 ? summaries.first(where: { $0.title == String(parts[2]) }) : summaries.first) {
                let hit = HistoricalMeetingHit(
                    id: "\(day)|\(match.conversationStartMS)", day: day,
                    conversationStartMS: match.conversationStartMS, timeMS: match.conversationStartMS,
                    title: match.title, snippet: match.summary, score: 1, citation: citation
                )
                return (SourcePreview(title: citation, text: match.summary, file: nil), hit)
            }
            if let segments = try? store.segments(onDay: day),
               let conv = ConversationGrouper.group(segments).first(where: { DayTime.clockString(forMS: $0.startMS) == clock })
                ?? ConversationGrouper.group(segments).first {
                let snippet = conv.segments.prefix(12).map(\.displayText).joined(separator: "\n")
                let hit = HistoricalMeetingHit(
                    id: "\(day)|\(conv.startMS)", day: day,
                    conversationStartMS: conv.startMS, timeMS: conv.startMS,
                    title: "对话记录", snippet: snippet, score: 1, citation: citation
                )
                return (SourcePreview(title: citation, text: snippet, file: nil), hit)
            }
        }
        return (nil, nil)
    }

    // Resolve only exact indexed workspace files or verified meeting records. Model text must never become an arbitrary path or URL.
    @discardableResult
    func openCitation(_ citation: String, query: String, jumpImmediately: Bool = true) -> Task<Void, Never> {
        let pins = activeProfile?.pinnedMeetingKeys ?? []
        return Task { [weak self, store, index, engine] in
            let result = await Task.detached(priority: .userInitiated) {
                Self.resolveCitationPayload(citation, query: query, pins: pins, index: index, store: store)
            }.value
            guard let self, self.started, self.engine === engine else { return }
            self.sourcePreview = result.0
            self.previewedMeetingHit = result.1
            if let meeting = result.1 {
                if jumpImmediately {
                    self.transcript.jumpToConversation(day: meeting.day, conversationStartMS: meeting.conversationStartMS)
                }
            } else if result.0 == nil {
                self.notice = "出处已变化，请重新查证"
            }
        }
    }
}

#if EARPIECE_HUD_TESTS
private struct TestTranslationTransport: LLMStreamingTransport {
    func stream(_ request: URLRequest) async throws -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { stream in
            stream.yield("好")
            stream.yield("的")
            stream.finish()
        }
    }
}

extension CopilotCoordinator {
    func testQueuedChatsStopWhenModelDisabled() async {
        started = true
        settings.llm = LLMSettings(enabled: true, preset: .ollama, copilotModel: "mock")
        let hud = MeetingCopilotEngine(workspaceIndexer: index, store: store, streamingTransport: TestTranslationTransport())
        let app = MeetingCopilotEngine(workspaceIndexer: index, store: store, streamingTransport: TestTranslationTransport())
        engine = hud
        appChatEngine = app
        configure()
        await configuration?.value
        let gate = AsyncStream<Void>.makeStream()
        indexing = Task { for await _ in gate.stream {} }
        sendChatMessage("HUD")
        sendAppChatMessage("App")
        let pendingHUD = chatSend
        let pendingApp = appChatSend
        precondition(pendingHUD != nil && pendingApp != nil)
        await Task.yield()
        var disabled = settings
        disabled.llm.enabled = false
        disabled.copilotEnabled = false
        applySettings(disabled)
        gate.continuation.finish()
        await pendingHUD?.value
        await pendingApp?.value
        await configuration?.value
        let hudMessages = await hud.currentChatMessages()
        let appMessages = await app.currentChatMessages()
        precondition(pendingHUD?.isCancelled == true && pendingApp?.isCancelled == true)
        precondition(hudMessages.isEmpty && appMessages.isEmpty)
        shutdown()
    }

    func testOfflinePipeline(root: URL, draft: LiveUtterance, chunkID: Int64) async throws {
        recorder.updateSettings {
            $0.llm = LLMSettings(enabled: true, preset: .ollama, model: "mock")
            $0.selectPeerLanguageMode(.english)
        }
        started = true
        isHUDVisible = true
        demanding = true
        let liveEngine = engine
        chatInputText = "追问草稿"
        setAutoTranslateEnabled(false)
        precondition(autoPromptEnabled && !autoTranslateEnabled && peerLanguageMode == .english)
        receive([], draft)
        translateChunk(chunkID)
        precondition(translations.isEmpty && chunks.isEmpty && !liveTurns.isEmpty)
        setAutoPromptEnabled(false)
        precondition(!autoPromptEnabled && !autoTranslateEnabled && engine === liveEngine)
        receiveInsight(.init(focus: "已过期", lastTriggerReason: "peerQuestion"))
        precondition(!hasActiveInsight)
        setAutoTranslateEnabled(true)
        precondition(!autoPromptEnabled && autoTranslateEnabled && chatInputText == "追问草稿")
        precondition(!SettingsStore(store: store).load().autoPromptEnabled)
        precondition(SettingsStore(store: store).load().translatesPeerSpeech)
        translator = LiveTranslationService(streamingTransport: TestTranslationTransport())
        receive([], draft)
        await translations[draft.id]?.value
        precondition(liveTurns.first(where: { $0.id == draft.id.uuidString })?.translatedText == "好的")
        precondition(transcript.live.drafts.first(where: { $0.id == draft.id })?.translatedText == "好的")

        let first = try store.segments(chunkID: chunkID)[0]
        var peer = first
        peer.translatedText = nil
        var me = peer
        me.startMS += 100
        me.endMS += 100
        me.speakerLabel = "我"
        var alice = peer
        alice.startMS += 200
        alice.endMS += 200
        alice.endMS += 200
        alice.speakerLabel = "Alice"
        alice.text = "What is the next step?"
        var namedSelf = alice
        namedSelf.startMS += 100
        namedSelf.endMS += 100
        namedSelf.speakerID = "spk_self"
        namedSelf.speakerLabel = "Four"
        var duringPause = peer
        duringPause.startMS += 150
        duringPause.endMS += 150
        duringPause.text = "Ignore this part."
        var paused = settings
        paused.setAutoTranslateEnabled(false)
        applySettings(paused, at: 150)
        paused.setAutoTranslateEnabled(true)
        applySettings(paused, at: 200)
        precondition(overlapsTranslationPause(start: 148, end: 152))
        precondition(!overlapsTranslationPause(start: 200, end: 210))
        translator = LiveTranslationService(streamingTransport: TestTranslationTransport())
        try store.saveDraftSegments([peer, me, duringPause, alice, namedSelf], forChunkID: chunkID)
        translateChunk(chunkID)
        await chunks[chunkID]?.value
        let saved = try store.segments(chunkID: chunkID)
        precondition(saved.map(\.speakerLabel) == ["对方", "我", "对方", "Alice", "Four"])
        precondition(saved.map(\.translatedText) == ["好的", nil, nil, "好的", nil])
        setAutoPromptEnabled(true)
        await turnDelivery?.value
        precondition(autoPromptEnabled && autoTranslateEnabled && engine === liveEngine)
        precondition(liveTurns.first(where: { $0.id == draft.id.uuidString })?.translatedText == "好的")
        setAutoTranslateEnabled(false)
        precondition(liveTurns.first(where: { $0.id == draft.id.uuidString })?.translatedText == "好的")
        setAutoTranslateEnabled(true)

        let folder = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("Design.md")
        try "# IndexedPreview\nVerify the source".write(to: file, atomically: true, encoding: .utf8)
        _ = index.index(profile: CopilotWorkspaceProfile(name: "Preview", folderPaths: [folder.path]))
        let citation = index.search(query: "IndexedPreview")[0].citation
        await openCitation(citation, query: "IndexedPreview").value
        precondition(sourcePreview?.text.contains("Verify the source") == true)
        await openCitation("untrusted.md:2-3", query: "IndexedPreview").value
        precondition(sourcePreview == nil)

        await testHUDChat()
        // Only the secret changes. No real Keychain or model requests in this test.
        settings.llm.baseURL = "https://example.invalid/v1"
        settings.llm.preset = .deepseek
        let session = engine
        for key: String? in ["first", "replacement", nil] {
            let previousTranslator = translator
            loadLLMKey = { key }
            refreshLLMConfiguration()
            precondition(apiKey == nil && translator !== previousTranslator)
            await configuration?.value
            precondition(engine === session && apiKey == key && ready == (key != nil))
        }
        await testMeetingParticipants()
        shutdown()
    }

    private func drainChatCallbacks() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private func testHUDChat() async {
        let screen = NSRect(x: 0, y: 0, width: 1200, height: 900)
        func check(_ height: CGFloat, width: CGFloat = 428) {
            let frame = hudFrame(from: NSRect(x: 700, y: 700, width: 300, height: 100), in: screen)
            precondition(frame.size == NSSize(width: width, height: height) && frame.maxX == 1000 && frame.maxY == 800)
        }
        check(556)
        receiveInsight(.init(isStreaming: true, activeSearchStatus: "正在查询本地资料…"))
        check(556)
        receiveInsight(.init(focus: "交付时间", replies: [.init(stance: "确认", primaryText: "周五。")], lastUpdatedMS: 1000))
        check(556)
        receiveInsight(.init(isStreaming: true, lastUpdatedMS: 2000, activeSearchStatus: "正在查询本地资料…"))
        precondition(insightHistory.first?.snapshot.focus == "交付时间")
        receiveInsight(.init(focus: "预算上限", replies: [.init(stance: "说明", primaryText: "已锁定。")], lastUpdatedMS: 2001))
        precondition(insight.focus == "预算上限" && insightHistory.first?.snapshot.focus == "交付时间")
        clearInsightHistory()
        precondition(insightHistory.isEmpty)
        receiveInsight(.init())
        check(556)
        let small = NSRect(x: -800, y: 0, width: 800, height: 500)
        let limited = hudFrame(from: small, in: small)
        precondition(limited.height == 468 && limited.maxY == small.maxY && limited.maxX == small.maxX)
        setTranscriptExpanded(true)
        check(556)
        mentionBannerText = "test"
        check(556)
        dismissMentionBanner()
        setTranscriptExpanded(false)
        setEditingWorkspace(true)
        check(556)
        setEditingWorkspace(false)
        toggleCollapse()
        check(40, width: 256)
        toggleCollapse()
        check(556)
        updateCustomExpandedSize(NSSize(width: 560, height: 680), applyToPanel: false)
        check(680, width: 560)
        toggleCollapse()
        check(40, width: 256)
        toggleCollapse()
        check(680, width: 560)
        customExpandedSize = nil
        check(556)
        engine = MeetingCopilotEngine(workspaceIndexer: index, store: store, streamingTransport: TestTranslationTransport())
        loadLLMKey = { nil }
        configure()
        chatInputText = "  解释一下  "
        sendChatMessage()
        check(556)
        precondition(activeTab == .chat && chatInputText.isEmpty)
        await chatSend?.value
        await drainChatCallbacks()
        precondition(sawStreamingChat && chatMessages.map(\.text) == ["解释一下", "好的"])
        precondition(chatMessages.last?.isStreaming == false)
        chatInputText = "草稿"
        submitLookupQuery("继续")
        await chatSend?.value
        await drainChatCallbacks()
        precondition(chatInputText == "草稿" && chatMessages.count == 4)
        receiveInsight(.init(focus: "新提词"))
        precondition(hasUnreadInsight)
        clearChat()
        await chatClear?.value
        let remaining = await engine.currentChatMessages()
        precondition(remaining.isEmpty && chatMessages.isEmpty)
        selectTab(.teleprompter)
        precondition(!hasUnreadInsight)
        check(556)
        receiveInsight(.init())
        check(556)
    }

    private func testMeetingParticipants() async {
        let now: Int64 = 1_000_000
        let calendar = [
            CalendarMeeting(title: "已结束", startMS: 0, endMS: now - 180_001, attendees: ["无关"]),
            CalendarMeeting(title: "评审", startMS: now + 180_000, endMS: now + 300_000,
                            attendees: ["four", " alice ", "李四"])
        ]
        let window = MeetingParticipantSnapshot(activeSpeakerName: "张三", participants: ["张三", "Alice"])
        callStartedMS = now
        let merged = mergedSnapshot(window, meetings: calendar, aliases: ["Four"], now: now)
        precondition(merged.meetingTitle == "评审" && merged.participants == ["张三", "Alice", "李四"])
        precondition(merged.activeSpeakerName == "张三")
        let end = calendar[1].endMS
        let overtime = mergedSnapshot(window, meetings: [], aliases: ["Four"], now: end + 240_000)
        precondition(overtime == merged)
        let next = CalendarMeeting(title: "下一场", startMS: end + 300_000, endMS: end + 900_000, attendees: ["王五"])
        precondition(calendarMeeting(in: [next], now: next.startMS - 1) == calendar[1])
        precondition(calendarMeeting(in: [next], now: next.startMS) == next)
        precondition(calendarMeeting(in: calendar, now: end + 3_600_000) == calendar[1])
        precondition(calendarMeeting(in: calendar, now: end + 3_600_001) == nil)

        settings.llm.enabled = false
        settings.userNameAliases = "Four, 建明"
        settings.autoLearnMeetingVoiceprints = true
        deliveredTurns = []
        settings.copilotEnabled = true
        resetSession()
        await meetingUpdate?.value
        await speakerResolver.recordWindowActiveSpeaker("张三", atMS: now)
        let peer = LiveUtterance(startMS: now, text: "Four，你怎么看？", isFinal: true, track: .peer)
        receive([peer], nil)
        precondition(mentionBannerText == "👋 点到你了（Four）：Four，你怎么看？")
        await speakerResolutionTasks[peer.id]?.value
        precondition(liveTurns.first?.speakerName == "张三" && liveTurns.first?.speakerOrigin == .window)
        dismissMentionBanner()
        receive([peer], nil)
        precondition(mentionBannerText == nil && liveTurns.first?.mentionsMe == true)
        precondition(liveTurns.first?.speakerName == "张三")
        let mixed = LiveUtterance(startMS: now + 3000, text: "建明", isFinal: true, track: .mixed)
        precondition(shouldAutoLearn(peer) && !shouldAutoLearn(mixed))
        receive([peer, mixed], nil)
        precondition(mentionBannerText != nil)
        let me = LiveUtterance(startMS: now + 5000, text: "我是建明", isFinal: true, track: .me)
        receive([peer, mixed, me], nil)
        precondition(mentionBannerText == nil && liveTurns.last?.mentionsMe == false)
        await speakerResolutionTasks[mixed.id]?.value
        await turnDelivery?.value
        precondition(deliveredTurns.map(\.id) == [peer, peer, mixed, me].map { $0.id.uuidString })
        precondition(deliveredTurns[0].speakerName == nil && deliveredTurns[1].speakerName == "张三")
        precondition(deliveredTurns[1].mentionsMe)
        inCall = true
        participantSnapshot = merged
        // Associating a workspace mid-call must preserve live captions instead of wiping them.
        let midCallFolder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: midCallFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: midCallFolder) }
        saveWorkspaceProfile(CopilotWorkspaceProfile(name: "MidCallRepo", folderPaths: [midCallFolder.path]))
        precondition(activeProfile?.name == "MidCallRepo" && !liveTurns.isEmpty)
        // Ending a call must keep the HUD open (manual close only) and preserve live transcript content.
        isHUDVisible = true
        handleCallStateChanged(isActive: false)
        precondition(isHUDVisible && !inCall && !liveTurns.isEmpty)
        inCall = true
        mentionBannerText = "提醒"
        windowInspector.start(meeting: ActiveMeeting(app: .otherCall, processObjectIDs: []),
                              excludedSelfNames: []) { _ in }
        precondition(windowInspector.isPolling)
        var disabled = settings
        disabled.copilotEnabled = false
        applySettings(disabled)
        precondition(callStartedMS == nil && latchedCalendarMeeting == nil)
        precondition(!windowInspector.isPolling && participantSnapshot == MeetingParticipantSnapshot())
        precondition(mentionBannerText == nil)
        await meetingUpdate?.value
        resetSession()
        precondition(resolvedSpeakerByUtteranceID.isEmpty && speakerResolutionTasks.isEmpty && liveTurns.isEmpty)
    }
}
#endif
