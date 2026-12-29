import AearAudio
import AearCore
import AppKit
import Carbon.HIToolbox
import SwiftUI

enum HUDTab: String, CaseIterable { case teleprompter, chat }

@MainActor
final class CopilotCoordinator: ObservableObject {
    @Published private(set) var isHUDVisible = false
    @Published private(set) var isHUDCollapsed = false
    @Published private(set) var peerLanguageMode: PeerLanguageMode
    @Published private(set) var workspaceProfiles: [CopilotWorkspaceProfile] = []
    @Published private(set) var activeProfileID: String?
    @Published private(set) var activeBrief: WorkspaceBrief? {
        didSet { transcript.updateWorkspaceGlossaryTerms(activeBrief?.glossaryTerms ?? []) }
    }
    @Published private(set) var isIndexingWorkspace = false
    @Published private(set) var insight = CopilotInsightSnapshot()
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
    var isRecording: Bool { recorder.status == .recording }
    var isChatStreaming: Bool { chatMessages.last?.isStreaming == true }
    var hasActiveInsight: Bool {
        !insight.focus.isEmpty || !insight.subtext.isEmpty || !insight.replies.isEmpty ||
            insight.evidence != nil || !insight.interjectionCue.isEmpty
    }
    @Published private(set) var notice: String?
    @Published private(set) var sourcePreview: SourcePreview? { didSet { resizeHUD() } }

    struct SourcePreview {
        let title: String
        let text: String
        let file: URL?
    }

    private let recorder: RecorderController
    private let transcript: TranscriptController
    private let store: Store
    private var settings: AppSettings
    private var panel: NSPanel?
    private let hotkey = GlobalHotkey(binding: HotkeyBinding(keyCode: UInt32(kVK_ANSI_E), modifiers: [.option, .command]))
    private var started = false
    @Published private(set) var inCall = false
    @Published private(set) var participantSnapshot = MeetingParticipantSnapshot()
    @Published private(set) var mentionBannerText: String? { didSet { resizeHUD() } }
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
    private var meetingUpdate: Task<Void, Never>?
    private var permissionRefresh: Task<Void, Never>?
    private var autoShown = false
    private var demanding = false
    private var index = WorkspaceIndexer()
    private var engine: MeetingCopilotEngine
    private var translator = LiveTranslationService()
    private var configuration: Task<Void, Never>?
    private var indexing: Task<Void, Never>?
    private var apiKey: String?
    private var loadLLMKey: @Sendable () -> String? = {
        KeychainSecret.load(account: LLMClient.keychainAccount)
    }
    private var seen = Set<UUID>()
    private var translations: [UUID: Task<Void, Never>] = [:]
    private var chunks: [Int64: Task<Void, Never>] = [:]
    private var lastChunk: Task<Void, Never>?
    private var previousSessionIDs = Set<UUID>()

    init(recorder: RecorderController, transcript: TranscriptController) {
        self.recorder = recorder
        self.transcript = transcript
        store = transcript.databaseStore
        speakerResolver = LiveSpeakerResolver(
            store: transcript.databaseStore,
            matcherSettings: recorder.settings.diarization.sensitivity.matcherSettings
        )
        settings = recorder.settings
        peerLanguageMode = recorder.settings.peerLanguageMode
        activeProfileID = recorder.settings.activeWorkspaceProfileID
        engine = MeetingCopilotEngine(workspaceIndexer: index, store: transcript.databaseStore)
        do {
            workspaceProfiles = try store.copilotWorkspaceProfiles()
        } catch {
            notice = "工作区读取失败，\(error.localizedDescription)"
        }
        sessionGoal = activeProfile?.sessionGoal ?? ""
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
        handleCallStateChanged(isActive: recorder.activeMeeting != nil)
        updateDemand()
    }

    func shutdown() {
        started = false
        inCall = false
        permissionRefresh?.cancel()
        stopInspection()
        clearSpeakerTasks()
        hideHUD()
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
    }

    func toggleHUD() {
        isHUDVisible ? hideHUD() : showHUD()
    }

    func showHUD() {
        guard !isHUDVisible else { return }
        if panel == nil {
            let frame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1024, height: 768)
            panel = StealthCopilotPanel.makeStealthPanel(contentRect: .zero)
            let host = NSHostingView(rootView: CopilotHUD(coordinator: self))
            host.sizingOptions = []
            panel?.contentView = host
            panel?.setFrame(NSRect(x: frame.maxX - 446, y: frame.maxY - 60, width: 428, height: 44), display: false)
        }
        resizeHUD()
        panel?.orderFrontRegardless()
        isHUDVisible = true
        updateDemand()
    }

    func hideHUD() {
        panel?.orderOut(nil)
        isHUDVisible = false
        autoShown = false
        updateDemand()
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
        resizeHUD()
    }

    func setEditingWorkspace(_ editing: Bool) {
        isEditingWorkspace = editing
        resizeHUD()
    }

    private func hudFrame(from frame: NSRect, in bounds: NSRect) -> NSRect {
        let width: CGFloat = isHUDCollapsed ? 256 : 428
        let height: CGFloat
        if isHUDCollapsed {
            height = 40
        } else if sourcePreview != nil || isEditingWorkspace || activeTab == .chat {
            height = min(568, bounds.height - 32)
        } else if hasActiveInsight {
            height = min(556, bounds.height - 32)
        } else {
            height = (isTranscriptExpanded ? 356 : 284) + (mentionBannerText == nil ? 0 : 12)
        }
        return NSRect(x: max(bounds.minX, min(frame.maxX, bounds.maxX) - width),
                      y: max(bounds.minY, min(frame.maxY, bounds.maxY) - height),
                      width: width, height: height)
    }

    private func resizeHUD() {
        guard let panel, let bounds = (panel.screen ?? NSScreen.main)?.visibleFrame else { return }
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
        resetSession()
        if isActive { startInspection() }
        if isActive && settings.copilotEnabled && settings.copilotAutoPopupInCall && !isHUDVisible {
            showHUD()
            autoShown = true
        } else if !isActive && autoShown {
            hideHUD()
        }
        updateDemand()
    }

    private var userAliases: [String] {
        SelfMentionDetector.parseAliases(settings.userNameAliases,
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
        meetingUpdate = Task { [engine, meetingUpdate] in
            await meetingUpdate?.value
            await engine.updateMeetingContext(title: snapshot.meetingTitle, participants: snapshot.participants,
                                              userAliases: aliases)
        }
    }

    func setPeerLanguageMode(_ mode: PeerLanguageMode) {
        recorder.updateSettings { $0.peerLanguageMode = mode }
    }

    func applySettings(_ settings: AppSettings) {
        let old = self.settings
        self.settings = settings
        peerLanguageMode = settings.peerLanguageMode
        transcript.setPeerLanguageMode(peerLanguageMode)
        if !settings.copilotEnabled && autoShown { hideHUD() }
        updateDemand()
        let changedProfile = activeProfileID != settings.activeWorkspaceProfileID
        activeProfileID = settings.activeWorkspaceProfileID
        if changedProfile { sessionGoal = activeProfile?.sessionGoal ?? "" }
        guard started else { return }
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
        if changedProfile || old.userRoleBrief != settings.userRoleBrief || old.copilotEnabled != settings.copilotEnabled {
            rebuildWorkspace()
        } else if old.peerLanguageMode != peerLanguageMode || old.llm != settings.llm {
            cancelTranslations()
            configure()
        }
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

    func isConversationPinned(day: String, conversationStartMS: Int64) -> Bool {
        guard let profile = activeProfile else { return false }
        return profile.pinnedMeetingKeys.contains("\(day)#\(conversationStartMS)")
    }

    func togglePinConversationToActiveProfile(day: String, conversationStartMS: Int64, title: String) {
        var profile = activeProfile ?? CopilotWorkspaceProfile(name: title.isEmpty ? "会议备战" : title)
        let key = "\(day)#\(conversationStartMS)"
        if let idx = profile.pinnedMeetingKeys.firstIndex(of: key) {
            profile.pinnedMeetingKeys.remove(at: idx)
        } else {
            profile.pinnedMeetingKeys.append(key)
        }
        saveWorkspaceProfile(profile)
    }

    func pinConversationToActiveProfile(day: String, conversationStartMS: Int64, title: String) {
        var profile = activeProfile ?? CopilotWorkspaceProfile(name: title.isEmpty ? "会议备战" : title)
        let key = "\(day)#\(conversationStartMS)"
        guard !profile.pinnedMeetingKeys.contains(key) else { return }
        profile.pinnedMeetingKeys.append(key)
        saveWorkspaceProfile(profile)
    }

    func recentMeetings() async -> [ConversationSummaryRecord] {
        await Task.detached(priority: .utility) { [store] in
            (try? store.recentConversationSummaries(limitDays: 90)) ?? []
        }.value
    }

    private func rebuildWorkspace() {
        guard started else {
            sessionGoal = activeProfile?.sessionGoal ?? ""
            return
        }
        indexing?.cancel()
        cancelTranslations()
        let profile = activeProfile
        sessionGoal = profile?.sessionGoal ?? ""
        activeBrief = nil
        index = WorkspaceIndexer()
        isIndexingWorkspace = settings.copilotEnabled
        resetSession()
        guard settings.copilotEnabled else { return }
        let role = settings.userRoleBrief
        indexing = Task.detached(priority: .utility) { [weak self, index, store] in
            let pins = profile?.pinnedMeetingKeys ?? []
            let goal = profile?.sessionGoal.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            // Warm the segment cache even without a goal. Never add unrelated results
            // from the warm-up query to the model's workspace context.
            let warmOnly = goal.isEmpty && pins.isEmpty
            let history = try? store.rankRelevantHistory(query: warmOnly ? "会议" : goal, pinnedMeetingKeys: pins)
            guard !Task.isCancelled else { return }
            let brief = profile.map {
                index.index(profile: $0, historicalHits: warmOnly ? [] : history ?? [], userRoleBrief: role)
            }
            await MainActor.run { [weak self] in
                guard let self, !Task.isCancelled, self.index === index else { return }
                self.activeBrief = brief
                self.isIndexingWorkspace = false
                if brief != nil { self.configure() }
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

    private func resetSession() {
        // SpeechAnalyzer timestamps can lag wall time after silence suppression.
        // Exclude already displayed utterances by identity, not by the current clock.
        previousSessionIDs = Set(transcript.liveUtterances.map(\.id))
        sourcePreview = nil
        seen.removeAll()
        clearSpeakerTasks()
        liveTurns = []
        chatMessages = []
        chatInputText = ""
        hasUnreadInsight = false
        insight = CopilotInsightSnapshot()
        resizeHUD()
        for task in translations.values { task.cancel() }
        translations.removeAll()
        retireEngine()
        engine = MeetingCopilotEngine(workspaceIndexer: index, store: store)
        syncMeetingContext()
        configure()
    }

    /// Keychain writes do not change AppSettings. Keep the meeting context, but
    /// discard work authenticated with the previous key and resume unfinished chunks.
    func refreshLLMConfiguration() {
        let pendingChunks = chunks.keys.sorted()
        apiKey = nil
        cancelTranslations()
        configure()
        guard started, settings.copilotEnabled else { return }
        for id in pendingChunks { translateChunk(id) }
    }

    private func configure() {
        configuration?.cancel()
        let llm = settings.llm
        guard settings.copilotEnabled, started else {
            apiKey = nil
            return
        }
        configuration = Task { [weak self, engine, loadLLMKey] in
            let key = await Task.detached(priority: .utility) {
                llm.enabled && llm.requiresAPIKey ? loadLLMKey() : nil
            }.value
            guard let self, !Task.isCancelled else { return }
            self.apiKey = key
            await engine.configure(
                brief: self.activeBrief, userRoleBrief: self.settings.userRoleBrief,
                peerLanguageMode: self.peerLanguageMode, settings: llm, apiKey: key,
                pinnedMeetingKeys: self.activeProfile?.pinnedMeetingKeys ?? []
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
                    self.resizeHUD()
                }
            }
        }
    }

    private var ready: Bool {
        var llm = settings.llm
        llm.model = llm.effectiveCopilotModel
        return settings.copilotEnabled && llm.isReady(apiKey: apiKey)
    }

    private func receiveInsight(_ value: CopilotInsightSnapshot) {
        let wasActive = hasActiveInsight
        insight = value
        if activeTab == .chat && (!value.focus.isEmpty || !value.replies.isEmpty) { hasUnreadInsight = true }
        if wasActive != hasActiveInsight { resizeHUD() }
    }

    func submitLookupQuery(_ query: String) { sendChatMessage(query) }

    func sendChatMessage(_ preset: String? = nil) {
        let question = (preset ?? chatInputText).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty else { return }
        selectTab(.chat)
        guard settings.copilotEnabled else {
            notice = "请先在设置中启用副驾并配置 AI 模型"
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
            guard let self, !Task.isCancelled, self.started, self.engine === engine else { return }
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

    func triggerManualAssist() {
        selectTab(.teleprompter)
        Task { [weak self, engine] in
            await self?.indexing?.value
            await self?.meetingUpdate?.value
            await self?.configuration?.value
            guard let self, self.started, self.engine === engine else { return }
            guard self.ready else { self.notice = "请在设置中启用副驾并配置 AI 模型"; return }
            self.notice = nil
            await engine.triggerManualAssist()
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
        liveTurns = lines.suffix(12).map { annotatedTurn($0, aliases: aliases) }
        guard settings.copilotEnabled else { return }
        if peerLanguageMode != .chinese && settings.llm.enabled {
            for line in lines where line.track != .me && line.translatedText == nil &&
                !seen.contains(line.id) && translations[line.id] == nil {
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
            // An evicted ID would be interpreted as a new turn by the engine.
            guard let index = self.liveTurns.firstIndex(where: { $0.id == turn.id }) else { return }
            var updated = self.liveTurns[index]
            updated.speakerName = result.name
            updated.speakerOrigin = result.origin
            self.liveTurns[index] = updated
            self.enqueueTurn(updated)
        }
    }

    static func turn(_ line: LiveUtterance) -> CopilotTurn {
        CopilotTurn(id: line.id.uuidString, startMS: line.startMS,
                    role: line.track == .me ? .me : line.track == .peer ? .peer : .mixed,
                    text: line.text, translatedText: line.translatedText, isFinal: line.isFinal,
                    speakerName: line.speakerName, speakerOrigin: line.speakerOrigin)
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
            guard self.ready else { return }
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
        guard translations[line.id] != nil else { return }
        transcript.updateLiveTranslation(utteranceID: line.id, translatedText: text)
        if let i = liveTurns.firstIndex(where: { $0.id == line.id.uuidString }) {
            liveTurns[i].translatedText = text.isEmpty ? nil : text
        }
    }

    private func translateChunk(_ id: Int64) {
        guard settings.copilotEnabled, settings.llm.enabled, peerLanguageMode != .chinese, chunks[id] == nil else { return }
        // A backlog of sealed chunks must not compete with live translation.
        let task = Task(priority: .utility) { [weak self, store, translator, lastChunk] in
            await lastChunk?.value
            await self?.configuration?.value
            guard let self, !Task.isCancelled else { return }
            defer { if !Task.isCancelled { self.chunks[id] = nil } }
            guard self.ready else { return }
            let lines = await Task.detached(priority: .utility) {
                (try? store.segments(chunkID: id, includeMerged: false)) ?? []
            }.value
            for line in lines where line.speakerID != "spk_self" && line.speakerLabel != "我" &&
                line.mergedIntoID != SegmentRecord.suppressedCrosstalkSentinelID && line.translatedText == nil {
                guard !Task.isCancelled else { return }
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
    }

    // Resolve only exact indexed workspace files or verified meeting records. Model text must never become an arbitrary path or URL.
    @discardableResult
    func openCitation(_ citation: String, query: String) -> Task<Void, Never> {
        let pins = activeProfile?.pinnedMeetingKeys ?? []
        return Task { [weak self, store, index, engine] in
            let result = await Task.detached(priority: .userInitiated) { () -> (SourcePreview?, HistoricalMeetingHit?) in
                if let resolved = index.resolveCitation(citation) {
                    let passage = index.readFileWindow(absolutePath: resolved.url.path, aroundLine: resolved.line)
                    return (SourcePreview(title: citation, text: passage ?? "（无法读取文件片段）",
                                          file: passage == nil ? nil : resolved.url), nil)
                }
                if let hit = index.search(query: query, limit: 10).first(where: { $0.citation == citation }) {
                    let chunk = hit.chunk
                    let passage = index.readFileWindow(absolutePath: chunk.absolutePath, aroundLine: chunk.startLine)
                    return (SourcePreview(title: citation, text: passage ?? chunk.snippet,
                                          file: passage == nil ? nil : URL(fileURLWithPath: chunk.absolutePath)), nil)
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
            }.value
            guard let self, self.started, self.engine === engine else { return }
            self.sourcePreview = result.0
            if let meeting = result.1 {
                self.transcript.jumpToConversation(day: meeting.day, conversationStartMS: meeting.conversationStartMS)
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
    func testOfflinePipeline(root: URL, draft: LiveUtterance, chunkID: Int64) async throws {
        started = true
        demanding = true
        settings.llm.enabled = true
        settings.llm.model = "mock"
        settings.llm.baseURL = "http://localhost:11434/v1"
        peerLanguageMode = .english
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
        alice.speakerLabel = "Alice"
        alice.text = "What is the next step?"
        var namedSelf = alice
        namedSelf.startMS += 100
        namedSelf.endMS += 100
        namedSelf.speakerID = "spk_self"
        namedSelf.speakerLabel = "Four"
        try store.saveDraftSegments([peer, me, alice, namedSelf], forChunkID: chunkID)
        translateChunk(chunkID)
        await chunks[chunkID]?.value
        let saved = try store.segments(chunkID: chunkID)
        precondition(saved.map(\.speakerLabel) == ["对方", "我", "Alice", "Four"])
        precondition(saved.map(\.translatedText) == ["好的", nil, "好的", nil])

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
        check(284)
        setTranscriptExpanded(true)
        check(356)
        mentionBannerText = "test"
        check(368)
        dismissMentionBanner()
        setTranscriptExpanded(false)
        setEditingWorkspace(true)
        check(568)
        setEditingWorkspace(false)
        toggleCollapse()
        check(40, width: 256)
        toggleCollapse()
        engine = MeetingCopilotEngine(workspaceIndexer: index, store: store, streamingTransport: TestTranslationTransport())
        loadLLMKey = { nil }
        configure()
        chatInputText = "  解释一下  "
        sendChatMessage()
        check(568)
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
        check(284)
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
