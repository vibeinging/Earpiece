import AearAudio
import AearCore
import AppKit
import Carbon.HIToolbox
import SwiftUI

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
    @Published var quickLookupQuery = ""
    @Published private(set) var notice: String?
    @Published private(set) var sourcePreview: SourcePreview?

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
    private var inCall = false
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
        hideHUD()
        panel?.contentView = nil
        panel = nil
        hotkey.unregister()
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
            panel?.setFrame(NSRect(x: frame.maxX - 438, y: frame.maxY - 60, width: 420, height: 44), display: false)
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

    private func resizeHUD() {
        guard let panel, let bounds = (panel.screen ?? NSScreen.main)?.visibleFrame else { return }
        let w: CGFloat = isHUDCollapsed ? 252 : 420
        let h: CGFloat = isHUDCollapsed ? 48 : min(760, bounds.height - 32)
        let x = max(bounds.minX, min(panel.frame.maxX, bounds.maxX) - w)
        let y = max(bounds.minY, min(panel.frame.maxY, bounds.maxY) - h)
        panel.setFrame(NSRect(x: x, y: y, width: w, height: h), display: true)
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
        resetSession()
        if isActive && settings.copilotEnabled && settings.copilotAutoPopupInCall && !isHUDVisible {
            showHUD()
            autoShown = true
        } else if !isActive && autoShown {
            hideHUD()
        }
        updateDemand()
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
        Task { [engine] in
            await engine.setOnSnapshotUpdate(nil)
            await engine.resetSession()
        }
    }

    private func resetSession() {
        // SpeechAnalyzer timestamps can lag wall time after silence suppression.
        // Exclude already displayed utterances by identity, not by the current clock.
        previousSessionIDs = Set(transcript.liveUtterances.map(\.id))
        sourcePreview = nil
        seen.removeAll()
        liveTurns = []
        quickLookupQuery = ""
        insight = CopilotInsightSnapshot()
        for task in translations.values { task.cancel() }
        translations.removeAll()
        retireEngine()
        engine = MeetingCopilotEngine(workspaceIndexer: index, store: store)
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
                    self.insight = value
                }
            }
        }
    }

    private var ready: Bool {
        var llm = settings.llm
        llm.model = llm.effectiveCopilotModel
        return settings.copilotEnabled && llm.isReady(apiKey: apiKey)
    }

    func triggerManualAssist() {
        request(nil)
    }

    func submitLookupQuery(_ query: String) {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        request(text)
    }

    private func request(_ query: String?) {
        Task { [weak self, engine] in
            await self?.indexing?.value
            await self?.configuration?.value
            guard let self, self.started, self.engine === engine else { return }
            guard self.ready else { self.notice = "请在设置中启用副驾并配置 AI 模型"; return }
            self.notice = nil
            if let query {
                self.quickLookupQuery = ""
                await engine.manualLookupOrAsk(query)
            } else {
                await engine.triggerManualAssist()
            }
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
        liveTurns = lines.suffix(12).map(Self.turn)
        guard settings.copilotEnabled else { return }
        if peerLanguageMode != .chinese && settings.llm.enabled {
            for line in lines where line.track != .me && line.translatedText == nil &&
                !seen.contains(line.id) && translations[line.id] == nil {
                translateLive(line)
            }
        }
        for line in lines where line.isFinal && seen.insert(line.id).inserted {
            let turn = Self.turn(line)
            Task { [weak self, engine] in
                await self?.configuration?.value
                guard let self, self.started, self.engine === engine else { return }
                await engine.ingestTurn(turn)
            }
        }
    }

    static func turn(_ line: LiveUtterance) -> CopilotTurn {
        CopilotTurn(id: line.id.uuidString, startMS: line.startMS,
                    role: line.track == .me ? .me : line.track == .peer ? .peer : .mixed,
                    text: line.text, translatedText: line.translatedText, isFinal: line.isFinal)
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
            for line in lines where line.speakerLabel == "对方" && line.translatedText == nil {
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

    // Resolve only exact local search hits. Model text must never become an arbitrary path or URL.
    @discardableResult
    func openCitation(_ citation: String, query: String) -> Task<Void, Never> {
        let pins = activeProfile?.pinnedMeetingKeys ?? []
        return Task { [weak self, store, index, engine] in
            let result = await Task.detached(priority: .userInitiated) { () -> (SourcePreview?, HistoricalMeetingHit?) in
                if let hit = index.search(query: query, limit: 10).first(where: { $0.citation == citation }) {
                    let chunk = hit.chunk
                    let passage = index.readFileWindow(absolutePath: chunk.absolutePath, aroundLine: chunk.startLine)
                    return (SourcePreview(title: citation, text: passage ?? chunk.snippet,
                                          file: passage == nil ? nil : URL(fileURLWithPath: chunk.absolutePath)), nil)
                }
                let history = try? store.rankRelevantHistory(query: query, pinnedMeetingKeys: pins)
                guard let meeting = history?.first(where: { $0.citation == citation }) else { return (nil, nil) }
                return (SourcePreview(title: citation, text: meeting.snippet, file: nil), meeting)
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
        try store.saveDraftSegments([peer, me], forChunkID: chunkID)
        translateChunk(chunkID)
        await chunks[chunkID]?.value
        let saved = try store.segments(chunkID: chunkID)
        precondition(saved.map(\.translatedText) == ["好的", nil])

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
        shutdown()
    }
}
#endif
