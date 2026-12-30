import AearCore
import AppKit
import SwiftUI

fileprivate enum TimelineTaggingTarget: Identifiable {
    case segment(SegmentRecord)
    case turn([SegmentRecord])
    case conversation(Conversation)

    var id: String {
        switch self {
        case .segment(let s): return "seg-\(s.id)"
        case .turn(let segs): return "turn-\(segs.first?.id ?? 0)"
        case .conversation(let c): return "conv-\(c.startMS)"
        }
    }
}

/// Pure Tahoe Spatial Glass borderless document canvas (`#paper` in `dir-3.html`).
/// Zero nested boxes: clean hairline-divided sections for Core Summary, Action Items, Notes,
/// and 2-column Bilingual Transcript with one-click audio replay and semantic micro-capsules.
struct TranscriptTimelineView: View {
    @Environment(\.colorScheme) private var scheme
    @ObservedObject var recorder: RecorderController
    @ObservedObject var transcript: TranscriptController
    @ObservedObject var copilot: CopilotCoordinator
    @ObservedObject var updater: AppUpdateController
    @Binding var selection: TimelineSelection?
    @Binding var inlineFilter: String
    var openSettings: () -> Void
    var openSearch: () -> Void = {}
    var onAskMeeting: ((ConversationItemMeta, String) -> Void)? = nil

    @State private var taggingTarget: TimelineTaggingTarget?
    @State private var newSpeakerName = ""
    @State private var enrollingSpeaker: SpeakerRecord?
    @State private var triggeredUpdateHere = false
    @AppStorage("earpiece.dismissedSenseVoicePrompt") private var dismissedSenseVoicePrompt = false
    @AppStorage("aear.dismissedSelfVoicePrompt") private var dismissedSelfVoicePrompt = false

    var body: some View {
        VStack(spacing: 0) {
            topBanners

            ZStack(alignment: .bottom) {
                Group {
                    switch selection {
                    case .live:
                        LiveDetailPane(
                            recorder: recorder,
                            live: transcript.live,
                            transcript: transcript,
                            copilot: copilot
                        )
                    case .standaloneNotes:
                        StandaloneNotesDetailPane(notes: filteredStandaloneNotes, transcript: transcript)
                    case .conversation(let startMS):
                        if let meta = filteredItems.first(where: { $0.id == startMS }) {
                            ConversationDetailPane(
                                meta: meta,
                                recorder: recorder,
                                transcript: transcript,
                                copilot: copilot,
                                isRefining: transcript.refiningConversationIDs.contains(meta.id),
                                isSummarizing: transcript.summarizingConversationIDs.contains(meta.id),
                                nowPlayingID: transcript.nowPlayingID,
                                isPlayerPlaying: transcript.player.isPlaying,
                                isPlayerSingleSentence: transcript.player.isSingleSentence,
                                speakers: transcript.speakers,
                                hasSelfVoiceprint: transcript.hasSelfVoiceprint,
                                userAliases: SelfMentionDetector.effectiveAliases(
                                    recorder.settings.userNameAliases,
                                    fallbackSelfSpeakerName: transcript.speakers.first(where: \.isSelf)?.name
                                ),
                                onTagTarget: { taggingTarget = $0 },
                                onEnrollSelf: { enrollingSpeaker = transcript.ensureSelfSpeaker() },
                                onAskAI: onAskMeeting
                            )
                        } else {
                            TimelineEmptyMessage(
                                inlineFilter: inlineFilter,
                                readiness: transcript.readiness,
                                isToday: transcript.day == DayTime.dayKey(for: Date()),
                                copilot: copilot
                            )
                        }
                    case nil:
                        TimelineEmptyMessage(
                            inlineFilter: inlineFilter,
                            readiness: transcript.readiness,
                            isToday: transcript.day == DayTime.dayKey(for: Date()),
                            copilot: copilot
                        )
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                PlaybackCapsule(player: transcript.player)
                    .padding(.bottom, 18)
                    .animation(.spring(response: 0.3, dampingFraction: 0.85), value: transcript.player.segment != nil)
            }
        }
        .onAppear {
            syncSelectionIfNeeded()
        }
        .onChange(of: transcript.conversationItems) { _, _ in
            syncSelectionIfNeeded()
        }
        .onChange(of: transcript.day) { _, _ in
            if transcript.requestedConversationStartMS == nil {
                selection = nil
            }
            syncSelectionIfNeeded()
        }
        .onChange(of: transcript.requestedConversationStartMS) { _, requested in
            if let requested {
                selection = .conversation(requested)
                transcript.requestedConversationStartMS = nil
            }
        }
        .onChange(of: inlineFilter) { _, _ in
            syncSelectionIfNeeded()
        }
        .sheet(item: $taggingTarget) { target in
            newSpeakerSheet(for: target)
        }
        .sheet(item: $enrollingSpeaker) { speaker in
            VoiceEnrollmentSheet(speaker: speaker, recorder: recorder, transcript: transcript)
        }
    }

    // MARK: - Filtered Items

    private var filteredItems: [ConversationItemMeta] {
        let query = inlineFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return transcript.conversationItems }
        return transcript.conversationItems.compactMap { meta in
            if meta.displayTitle.localizedCaseInsensitiveContains(query)
                || (meta.summary?.summary.localizedCaseInsensitiveContains(query) ?? false) {
                return meta
            }
            let matching = meta.conversation.segments.filter {
                $0.displayText.localizedCaseInsensitiveContains(query)
                    || $0.text.localizedCaseInsensitiveContains(query)
                    || ($0.translatedText?.localizedCaseInsensitiveContains(query) ?? false)
                    || ($0.displaySpeaker?.localizedCaseInsensitiveContains(query) ?? false)
            }
            guard !matching.isEmpty else { return nil }
            let filteredConv = Conversation(
                startMS: meta.conversation.startMS,
                endMS: meta.conversation.endMS,
                segments: matching
            )
            return ConversationItemMeta(
                conversation: filteredConv,
                meeting: meta.meeting,
                sourceBadge: meta.sourceBadge,
                notes: meta.notes,
                summary: meta.summary,
                isAmbientBystander: meta.isAmbientBystander,
                isDualTrackCall: meta.isDualTrackCall,
                isNoiseSnippet: meta.isNoiseSnippet,
                displayTitle: meta.displayTitle,
                previewText: meta.previewText
            )
        }
    }

    private var filteredSubstantive: [ConversationItemMeta] {
        filteredItems.filter { !$0.isNoiseSnippet }
    }

    private var filteredStandaloneNotes: [NoteRecord] {
        let query = inlineFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return transcript.standaloneNotes }
        return transcript.standaloneNotes.filter { $0.text.localizedCaseInsensitiveContains(query) }
    }

    private var isTodayUnfiltered: Bool {
        inlineFilter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && transcript.day == DayTime.dayKey(for: Date())
    }

    private func syncSelectionIfNeeded() {
        if let requested = transcript.requestedConversationStartMS,
           filteredItems.contains(where: { $0.id == requested }) {
            selection = .conversation(requested)
            transcript.requestedConversationStartMS = nil
            return
        }
        switch selection {
        case .conversation(let id):
            if filteredItems.contains(where: { $0.id == id }) { return }
        case .live:
            if isTodayUnfiltered { return }
        case .standaloneNotes:
            if !filteredStandaloneNotes.isEmpty { return }
        case nil:
            break
        }
        if let first = filteredSubstantive.first {
            selection = .conversation(first.id)
        } else if let firstAny = filteredItems.first {
            selection = .conversation(firstAny.id)
        } else if !filteredStandaloneNotes.isEmpty {
            selection = .standaloneNotes
        } else if isTodayUnfiltered && (recorder.status == .recording || !transcript.live.isEmpty) {
            selection = .live
        } else {
            selection = nil
        }
    }

    // MARK: - Top Banners (Only rendered when needed)

    @ViewBuilder
    private var topBanners: some View {
        VStack(spacing: 0) {
            updateBannerView
            if transcript.asrBackend == .autoSenseVoice,
               transcript.senseVoiceModelStatus == .notDownloaded, !dismissedSenseVoicePrompt {
                senseVoicePromptBanner
            }
            if transcript.readiness != .ready {
                ReadinessBanner(transcript: transcript)
            }
            if let autoSummary = transcript.recentAutoSummaryBanner {
                autoSummaryBanner(autoSummary)
            }
            if shouldShowSelfVoicePrompt {
                selfVoicePromptBanner
            }
            if let banner = transcript.linkBanner {
                linkBannerView(banner)
            }
            if let aiError = transcript.aiActionError {
                aiErrorBanner(aiError)
            }
            if let problem = transcript.playbackProblem {
                HStack(spacing: 8) {
                    Image(systemName: "speaker.slash.fill").foregroundStyle(AearTheme.coralAmber)
                    Text(problem).font(AearFont.callout).foregroundStyle(AearTheme.coralInk(scheme))
                    Spacer()
                }
                .padding(.horizontal, 38)
                .padding(.vertical, 8)
                .background(AearTheme.coralTintFill(scheme))
            }
        }
    }

    @ViewBuilder
    private var updateBannerView: some View {
        switch updater.state {
        case .available(let release) where updater.dismissedTag != release.tagName:
            let firstLine = release.notes
                .split(separator: "\n", omittingEmptySubsequences: true)
                .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "-#* ")) }
                .first { !$0.isEmpty }
                ?? "点击一键下载、校验签名并自动重启升级。"
            HStack(spacing: 12) {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(AearTheme.cerulean)

                VStack(alignment: .leading, spacing: 2) {
                    Text("发现新版本 v\(release.version.description)")
                        .font(AearFont.calloutMedium)
                    Text(firstLine)
                        .font(AearFont.meta)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                Link("更新日志", destination: release.htmlURL)
                    .font(AearFont.metaMedium)
                    .foregroundStyle(.secondary)

                Button("立即更新") {
                    triggeredUpdateHere = true
                    updater.downloadAndInstall(release)
                }
                .buttonStyle(.borderedProminent)
                .tint(AearTheme.cerulean)
                .controlSize(.small)

                Button("稍后") {
                    updater.dismissBanner(for: release.tagName)
                }
                .buttonStyle(.plain)
                .font(AearFont.meta)
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 38)
            .padding(.vertical, 10)
            .background(AearTheme.ceruleanTintFill(scheme).opacity(0.75))

        case .downloading(let release, let progress):
            HStack(spacing: 10) {
                Image(systemName: "arrow.down.circle.fill").foregroundStyle(AearTheme.cerulean)
                Text("正在下载 v\(release.version.description)…").font(AearFont.calloutMedium)
                ProgressView(value: progress).frame(width: 140).tint(AearTheme.cerulean)
                Text("\(Int((progress * 100).rounded()))%").font(AearFont.mono).foregroundStyle(AearTheme.ceruleanInk(scheme))
                Spacer()
            }
            .padding(.horizontal, 38)
            .padding(.vertical, 9)
            .background(AearTheme.ceruleanTintFill(scheme).opacity(0.75))

        case .installing(let release, let step):
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("正在更新至 v\(release.version.description)：\(step)")
                    .font(AearFont.callout)
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 38)
            .padding(.vertical, 9)
            .background(AearTheme.ceruleanTintFill(scheme).opacity(0.75))

        case .error(let message) where triggeredUpdateHere:
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(AearTheme.coralAmber)
                Text(message).font(AearFont.meta).foregroundStyle(AearTheme.coralInk(scheme)).lineLimit(2)
                Spacer()
                Button("重试") { updater.checkNow() }.buttonStyle(.bordered).controlSize(.small)
                Button("关闭") { triggeredUpdateHere = false }.buttonStyle(.plain).font(AearFont.meta)
            }
            .padding(.horizontal, 38)
            .padding(.vertical, 9)
            .background(AearTheme.coralTintFill(scheme))

        default:
            EmptyView()
        }
    }

    private var shouldShowSelfVoicePrompt: Bool {
        transcript.diarizationSettings.provider == .localModel
            && !transcript.hasSelfVoiceprint
            && !dismissedSelfVoicePrompt
    }

    private var senseVoicePromptBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "waveform").foregroundStyle(AearTheme.cerulean)
            Text("下载本机 SenseVoice 中英混识小模型，彻底告别同音乱码与中英夹杂错字")
                .font(AearFont.callout)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button("立即下载") { transcript.downloadSenseVoiceModel() }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .tint(AearTheme.cerulean)
            Button { dismissedSenseVoicePrompt = true } label: {
                Image(systemName: "xmark").foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭 SenseVoice 下载提示")
        }
        .padding(.horizontal, 38)
        .padding(.vertical, 9)
        .background(AearTheme.ceruleanTintFill(scheme).opacity(0.65))
    }

    private var selfVoicePromptBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "waveform.badge.mic")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(AearTheme.cerulean)
            Text("还没记住你的声音：念 8 秒示例句创建本机声纹，之后自动标出所有「我」说的话。")
                .font(AearFont.meta)
                .foregroundStyle(.primary)
                .lineLimit(1)
            Spacer()
            Button("念一段话（8 秒）") {
                enrollingSpeaker = transcript.ensureSelfSpeaker()
            }
            .buttonStyle(.borderedProminent)
            .tint(AearTheme.cerulean)
            .controlSize(.small)

            Button("稍后") {
                dismissedSelfVoicePrompt = true
            }
            .buttonStyle(.plain)
            .font(AearFont.meta)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 38)
        .padding(.vertical, 9)
        .background(AearTheme.ceruleanTintFill(scheme).opacity(0.55))
    }

    private func autoSummaryBanner(_ summary: ConversationSummaryRecord) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "sparkles").foregroundStyle(AearTheme.cerulean)
            let todoSuffix = summary.actionItems.isEmpty ? "" : " · 提取 \(summary.actionItems.count) 条待办"
            Text("刚完成纪要：《\(summary.title)》\(todoSuffix)")
                .font(AearFont.callout)
                .lineLimit(1)
            Spacer()
            Button("查看纪要") {
                transcript.jumpToConversation(day: summary.day, conversationStartMS: summary.conversationStartMS)
                transcript.dismissAutoSummaryBanner()
            }
            .buttonStyle(.borderedProminent)
            .tint(AearTheme.cerulean)
            .controlSize(.small)

            Button("知道了") {
                transcript.dismissAutoSummaryBanner()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 38)
        .padding(.vertical, 9)
        .background(AearTheme.ceruleanTintFill(scheme).opacity(0.65))
    }

    private func aiErrorBanner(_ message: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(AearTheme.coralAmber)
            Text(message).font(AearFont.callout).lineLimit(2)
            Spacer()
            Button("去配置") {
                transcript.aiActionError = nil
                openSettings()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            Button { transcript.aiActionError = nil } label: {
                Image(systemName: "xmark").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 38)
        .padding(.vertical, 9)
        .background(AearTheme.coralTintFill(scheme))
    }

    private func linkBannerView(_ banner: TranscriptController.LinkBanner) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "sparkles").foregroundStyle(AearTheme.cerulean)
            Text(banner.message).font(AearFont.callout)
            Spacer()
            Button("撤销") { transcript.undoLastLink() }.buttonStyle(.bordered).controlSize(.small)
            Button { transcript.dismissLinkBanner() } label: {
                Image(systemName: "xmark").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 38)
        .padding(.vertical, 9)
        .background(AearTheme.ceruleanTintFill(scheme).opacity(0.55))
    }

    // MARK: - Speaker Creation Sheet

    private func apply(speaker: SpeakerRecord?, to target: TimelineTaggingTarget) {
        switch target {
        case .segment(let segment):
            transcript.assignSpeaker(speaker, to: segment)
        case .turn(let segments):
            transcript.assignSpeaker(speaker, toSegments: segments)
        case .conversation(let conversation):
            transcript.assignSpeaker(speaker, toConversation: conversation)
        }
    }

    private func newSpeakerSheet(for target: TimelineTaggingTarget) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("新建说话人")
                .font(.headline)
            TextField("例如：同事 A、产品经理", text: $newSpeakerName)
                .textFieldStyle(.roundedBorder)
            HStack {
                Spacer()
                Button("取消") { taggingTarget = nil }
                Button("确定") {
                    if let created = transcript.addSpeaker(name: newSpeakerName) {
                        apply(speaker: created, to: target)
                    }
                    taggingTarget = nil
                }
                .keyboardShortcut(.defaultAction)
                .disabled(newSpeakerName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 300)
    }
}

// MARK: - Borderless Pure Porcelain Document Pane

private struct ConversationDetailPane: View {
    @Environment(\.colorScheme) private var scheme
    let meta: ConversationItemMeta
    @ObservedObject var recorder: RecorderController
    let transcript: TranscriptController
    @ObservedObject var copilot: CopilotCoordinator
    let isRefining: Bool
    let isSummarizing: Bool
    let nowPlayingID: Int64?
    let isPlayerPlaying: Bool
    let isPlayerSingleSentence: Bool
    let speakers: [SpeakerRecord]
    let hasSelfVoiceprint: Bool
    let userAliases: [String]
    let onTagTarget: (TimelineTaggingTarget) -> Void
    let onEnrollSelf: () -> Void
    let onAskAI: ((ConversationItemMeta, String) -> Void)?

    @State private var copied = false
    @State private var copiedSummary = false
    @State private var isAnnotating = false
    @State private var annotationDraft = ""
    @State private var isTranscriptExpanded = true
    @AppStorage("earpiece.transcriptParagraphMode") private var paragraphMode = true

    private var conversationDay: String {
        meta.conversation.segments.first?.day ?? transcript.day
    }

    private var isPinnedToPrep: Bool {
        copilot.isConversationPinned(day: conversationDay, conversationStartMS: meta.conversation.startMS)
    }

    private var hasTranslation: Bool {
        meta.conversation.segments.contains {
            ($0.translatedText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
        }
    }

    var body: some View {
        let attendees = meta.meeting?.attendees ?? []
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    // 1. Minimal Tahoe top tools bar (comfortably below hiddenTitleBar drag zone)
                    toolsBar(attendees: attendees)

                    // 2. Hero Title + Semantic Metadata Row
                    VStack(alignment: .leading, spacing: 9) {
                        Text(meta.displayTitle)
                            .font(AearFont.heroTitle)
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)

                        HStack(spacing: 8) {
                            Text(subtitleLine)
                                .font(.system(size: 13))
                                .foregroundStyle(AearTheme.secondaryInk(scheme))
                                .monospacedDigit()

                            if transcript.readiness == .ready {
                                TahoeTagPill(text: "本地就绪", style: .green, showDot: true)
                            }
                            if meta.isDualTrackCall {
                                TahoeTagPill(text: "双轨通话", style: .blue)
                            }
                            if hasTranslation {
                                TahoeTagPill(text: "含英文同传", style: .neutral)
                            }
                            if meta.isAmbientBystander {
                                TahoeTagPill(text: "旁听", style: .neutral)
                                    .help("未检测到「我」发言，已自动跳过 AI 总结与待办提取")
                            }
                        }
                    }
                    .padding(.top, 4)

                    // 3. Borderless Section: Core Summary (核心结论)
                    if let summary = meta.summary {
                        summarySection(summary)
                        if !summary.actionItems.isEmpty {
                            actionItemsSection(summary)
                        }
                    } else if !meta.isNoiseSnippet {
                        summarizePromptSection
                    }

                    // 4. Optional Borderless Section: My Notes (我的要点)
                    if !meta.notes.isEmpty || isAnnotating {
                        notesSection
                    }

                    // 5. Borderless Section: Transcript (原话逐字稿)
                    transcriptSection(attendees: attendees)
                }
                .frame(maxWidth: 880, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 38)
                .padding(.top, 22)
                .padding(.bottom, transcript.player.segment != nil ? 96 : 36)
            }
            .onChange(of: nowPlayingID) { _, id in
                guard let id, isPlayerPlaying, isTranscriptExpanded else { return }
                withAnimation(.easeInOut(duration: 0.2)) {
                    proxy.scrollTo(id, anchor: .center)
                }
            }
        }
    }

    // MARK: - Top Minimal Tools Bar

    private func toolsBar(attendees: [String]) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 7) {
                if recorder.status == .recording {
                    RecordingDot(status: .recording, size: 7)
                    Text(recorder.activeMeeting.map { "\($0.app.displayName) · 双轨分声道录制中" } ?? "正在录制 · 离线转写中")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(AearTheme.secondaryInk(scheme))
                } else {
                    Circle()
                        .fill(AearTheme.pineGreen)
                        .frame(width: 7, height: 7)
                    Text(recorder.status == .standby ? "静默监听通话中 · 本地就绪" : "本机离线记录")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(AearTheme.secondaryInk(scheme))
                }
            }

            Spacer(minLength: 10)

            // Primary Tahoe pill action: 加入备战
            Button {
                copilot.togglePinConversationToActiveProfile(
                    day: conversationDay,
                    conversationStartMS: meta.conversation.startMS,
                    title: meta.displayTitle
                )
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: isPinnedToPrep ? "checkmark" : "sparkles")
                        .font(.system(size: 11.5, weight: .semibold))
                    Text(isPinnedToPrep ? "已加入备战" : "加入备战")
                        .font(.system(size: 12.5, weight: .medium))
                }
                .foregroundStyle(isPinnedToPrep ? AearTheme.pineGreenInk(scheme) : AearTheme.neutralPillInk(scheme))
                .padding(.horizontal, 11)
                .padding(.vertical, 5.5)
                .background(
                    isPinnedToPrep ? AearTheme.pineGreenTintFill(scheme) : AearTheme.subtleFill(scheme),
                    in: Capsule()
                )
            }
            .buttonStyle(.plain)
            .help(isPinnedToPrep ? "已关联到当前会前备战预设，点击移出" : "把这场会议加入副驾的会前备战知识库")

            // Ask built-in Mini-Pi Agent about this meeting
            if let onAskAI {
                Button {
                    onAskAI(meta, conversationDay)
                } label: {
                    HStack(spacing: 4.5) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 11.5, weight: .semibold))
                        Text("问 AI")
                            .font(.system(size: 12.5, weight: .medium))
                    }
                    .foregroundStyle(AearTheme.ceruleanInk(scheme))
                    .padding(.horizontal, 11)
                    .padding(.vertical, 5.5)
                    .background(AearTheme.ceruleanTintFill(scheme), in: Capsule())
                }
                .buttonStyle(.plain)
                .help("在主窗口打开「问 AI」并关联本场会议上下文（⌘J）")
            }

            // Generate / Regenerate AI summary pill
            Button {
                transcript.summarizeConversation(meta.conversation)
            } label: {
                HStack(spacing: 5) {
                    if isSummarizing {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "wand.and.stars")
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                    Text(meta.summary == nil ? "AI 纪要" : "重生成")
                        .font(.system(size: 12.5, weight: .medium))
                }
                .foregroundStyle(meta.summary == nil ? Color.white : AearTheme.ceruleanInk(scheme))
                .padding(.horizontal, 11)
                .padding(.vertical, 5.5)
                .background(
                    meta.summary == nil ? AearTheme.cerulean : AearTheme.ceruleanTintFill(scheme),
                    in: Capsule()
                )
            }
            .buttonStyle(.plain)
            .disabled(isSummarizing)
            .help("AI 生成核心结论与待办")

            // Quick note button
            Button {
                if isAnnotating {
                    isAnnotating = false
                } else {
                    annotationDraft = ""
                    isAnnotating = true
                }
            } label: {
                Image(systemName: "square.and.pencil")
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(isAnnotating ? AearTheme.cerulean : AearTheme.secondaryInk(scheme))
                    .frame(width: 30, height: 30)
                    .background(isAnnotating ? AearTheme.ceruleanTintFill(scheme) : Color.clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .buttonStyle(.plain)
            .help("给本场记录添加要点批注")

            // Copy full content icon button
            Button {
                let payload = meta.summary != nil
                    ? transcript.formatFullConversationMarkdown(meta)
                    : transcript.formatConversation(meta.conversation)
                copyText(payload)
                copied = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { copied = false }
            } label: {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(copied ? AearTheme.pineGreen : AearTheme.secondaryInk(scheme))
                    .frame(width: 30, height: 30)
            }
            .buttonStyle(.plain)
            .help(meta.summary != nil ? "复制完整 AI 纪要与原话" : "复制本场原话逐字稿")

            // Stealth Copilot HUD quick toggle icon (⌥⌘E)
            Button {
                copilot.toggleHUD()
            } label: {
                Image(systemName: "waveform")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(copilot.isHUDVisible ? AearTheme.cerulean : AearTheme.secondaryInk(scheme))
                    .frame(width: 30, height: 30)
                    .background(
                        copilot.isHUDVisible ? AearTheme.ceruleanTintFill(scheme) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )
            }
            .buttonStyle(.plain)
            .help(copilot.isHUDVisible ? "隐藏防投屏耳返（⌥⌘E）" : "显示防投屏耳返（⌥⌘E）")

            // Overflow actions menu
            Menu {
                if let summary = meta.summary {
                    Button {
                        copyText(TranscriptController.formatSummaryText(
                            title: meta.displayTitle,
                            day: conversationDay,
                            startMS: meta.conversation.startMS,
                            endMS: meta.conversation.endMS,
                            summary: summary,
                            notes: meta.notes
                        ))
                    } label: {
                        Label("仅复制 AI 纪要（适合发群）", systemImage: "doc.text")
                    }
                }
                Button {
                    copyText(transcript.formatConversation(meta.conversation))
                } label: {
                    Label("仅复制原话逐字稿", systemImage: "text.alignleft")
                }
                Button {
                    exportMarkdown(meta)
                } label: {
                    Label("导出 Markdown 文件…", systemImage: "square.and.arrow.up")
                }

                Divider()

                Button {
                    transcript.refineConversation(meta.conversation)
                } label: {
                    Label(isRefining ? "AI 纠错中…" : "AI 融合纠错", systemImage: "wand.and.stars")
                }
                .disabled(isRefining)

                Divider()

                Menu("标记整场说话人") {
                    SpeakerMenuItems(
                        attendees: attendees,
                        speakers: speakers,
                        hasSelfVoiceprint: hasSelfVoiceprint,
                        onAssign: { speaker in
                            transcript.assignSpeaker(speaker, toConversation: meta.conversation)
                        },
                        onEnrollSelf: onEnrollSelf,
                        onEnsureAttendee: { attendee in
                            transcript.assignSpeaker(transcript.ensureSpeaker(named: attendee), toConversation: meta.conversation)
                        },
                        onCreateNew: {
                            onTagTarget(.conversation(meta.conversation))
                        }
                    )
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(AearTheme.secondaryInk(scheme))
                    .frame(width: 28, height: 28)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
        }
        .padding(.bottom, 16)
    }

    private var subtitleLine: String {
        var parts: [String] = []
        if let source = meta.sourceBadge {
            parts.append(source.label)
        }
        parts.append("\(shortTime(meta.conversation.startMS)) – \(shortTime(meta.conversation.endMS))")
        parts.append(DayTime.durationString(ms: meta.conversation.durationMS))
        return parts.joined(separator: " · ")
    }

    // MARK: - Section 1: Core Summary (Borderless)

    private var summarizePromptSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            sectionDivider
            HStack(spacing: 10) {
                Image(systemName: "sparkles")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(AearTheme.cerulean)
                Text("还没有为这场记录提取核心结论与待办")
                    .font(AearFont.callout)
                    .foregroundStyle(AearTheme.secondaryInk(scheme))
                Spacer()
                Button {
                    transcript.summarizeConversation(meta.conversation)
                } label: {
                    Text(isSummarizing ? "正在生成…" : "立即生成")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(AearTheme.cerulean, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(isSummarizing)
            }
            .padding(.top, 16)
        }
    }

    private func summarySection(_ summary: ConversationSummaryRecord) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionDivider

            HStack(spacing: 8) {
                Text("核心结论")
                    .font(AearFont.sectionTitle)
                Text(summary.model)
                    .font(AearFont.meta)
                    .foregroundStyle(AearTheme.secondaryInk(scheme).opacity(0.75))
                Spacer()

                Button {
                    copyText(TranscriptController.formatSummaryText(
                        title: meta.displayTitle,
                        day: conversationDay,
                        startMS: meta.conversation.startMS,
                        endMS: meta.conversation.endMS,
                        summary: summary,
                        notes: meta.notes
                    ))
                    copiedSummary = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { copiedSummary = false }
                } label: {
                    Label(copiedSummary ? "已复制纪要" : "复制纪要", systemImage: copiedSummary ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(copiedSummary ? AearTheme.pineGreenInk(scheme) : AearTheme.ceruleanInk(scheme))
                }
                .buttonStyle(.plain)
                .help("一键复制结构化纪要，适合发群")

                Button {
                    transcript.deleteConversationSummary(for: meta.conversation)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(AearTheme.secondaryInk(scheme))
                }
                .buttonStyle(.plain)
                .help("移除这条 AI 纪要")
            }
            .padding(.top, 16)

            if !summary.summary.isEmpty {
                Text(summary.summary)
                    .font(AearFont.body)
                    .foregroundStyle(.primary)
                    .lineSpacing(5)
                    .textSelection(.enabled)
            }

            if !summary.keyPoints.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(summary.keyPoints, id: \.self) { point in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Circle()
                                .fill(AearTheme.cerulean.opacity(0.65))
                                .frame(width: 4.5, height: 4.5)
                                .offset(y: -2)
                            Text(point)
                                .font(AearFont.callout)
                                .foregroundStyle(AearTheme.secondaryInk(scheme))
                                .lineSpacing(4)
                                .textSelection(.enabled)
                        }
                    }
                }
                .padding(.top, 2)
            }
        }
    }

    // MARK: - Section 2: Action Items (Borderless Hairline Section)

    private func actionItemsSection(_ summary: ConversationSummaryRecord) -> some View {
        let openCount = summary.actionItems.filter { !$0.isDone }.count
        return VStack(alignment: .leading, spacing: 10) {
            sectionDivider

            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("待办")
                    .font(AearFont.sectionTitle)
                Text(openCount > 0 ? "\(openCount) 条未完成" : "已全部完成")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(openCount > 0 ? AearTheme.secondaryInk(scheme) : AearTheme.pineGreenInk(scheme))
            }
            .padding(.top, 16)

            VStack(alignment: .leading, spacing: 9) {
                ForEach(summary.actionItems) { item in
                    HStack(alignment: .top, spacing: 10) {
                        TahoeCheckbox(isChecked: item.isDone) {
                            withAnimation(.easeInOut(duration: 0.14)) {
                                transcript.toggleActionItem(in: summary, item: item)
                            }
                        }
                        .padding(.top, 2)

                        TahoeTagPill(
                            text: item.isDone ? "已完成 · \(item.owner)" : item.owner,
                            style: item.isDone ? .green : (item.owner == "我" ? .blue : .neutral)
                        )
                        .padding(.top, 1)

                        Text(item.task)
                            .font(AearFont.callout)
                            .foregroundStyle(item.isDone ? AearTheme.secondaryInk(scheme) : .primary)
                            .strikethrough(item.isDone, color: AearTheme.secondaryInk(scheme))
                            .lineSpacing(3.5)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)

                        Spacer(minLength: 8)

                        if let ms = item.timeMS {
                            Button {
                                transcript.jumpToTimeMS(ms, segmentID: item.segmentID, in: meta.conversation)
                            } label: {
                                HStack(spacing: 3) {
                                    Image(systemName: "play.fill").font(.system(size: 8))
                                    Text(DayTime.clockString(forMS: ms)).font(AearFont.mono)
                                }
                                .foregroundStyle(AearTheme.ceruleanInk(scheme))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2.5)
                                .background(AearTheme.ceruleanTintFill(scheme), in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .help("点击回听此处原音")
                        }
                    }
                }
            }
        }
    }

    // MARK: - Section 3: My Notes

    private var notesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionDivider

            Text("要点批注")
                .font(AearFont.sectionTitle)
                .padding(.top, 16)

            ForEach(meta.notes) { note in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(AearTheme.coralAmber)
                    Text(note.text)
                        .font(AearFont.callout)
                        .textSelection(.enabled)
                    Spacer()
                    Button {
                        transcript.deleteNote(note)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10.5))
                            .foregroundStyle(AearTheme.secondaryInk(scheme))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(AearTheme.coralTintFill(scheme).opacity(0.65), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            if isAnnotating {
                HStack(spacing: 8) {
                    TextField("输入本场会议要点 / 结论 / 备忘…", text: $annotationDraft)
                        .textFieldStyle(.plain)
                        .font(AearFont.callout)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(AearTheme.subtleFill(scheme), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .onSubmit { saveAnnotation() }
                    Button("保存", action: saveAnnotation)
                        .buttonStyle(.borderedProminent)
                        .tint(AearTheme.cerulean)
                        .controlSize(.small)
                        .disabled(annotationDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    // MARK: - Section 4: Two-Column Bilingual Transcript

    private func transcriptSection(attendees: [String]) -> some View {
        let turns = TranscriptTurnGrouper.groupSegments(meta.conversation.segments)
        return VStack(alignment: .leading, spacing: 10) {
            sectionDivider

            HStack(spacing: 8) {
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        isTranscriptExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 7) {
                        Text("原话逐字稿")
                            .font(AearFont.sectionTitle)
                            .foregroundStyle(.primary)
                        Text(
                            paragraphMode && turns.count < meta.conversation.segments.count
                                ? "\(turns.count) 段 · \(meta.conversation.segments.count) 句"
                                : "\(meta.conversation.segments.count) 句"
                        )
                            .font(AearFont.meta)
                            .foregroundStyle(AearTheme.secondaryInk(scheme))
                        Image(systemName: isTranscriptExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(AearTheme.secondaryInk(scheme))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Spacer()

                if isTranscriptExpanded && turns.count < meta.conversation.segments.count {
                    Button {
                        withAnimation(.easeInOut(duration: 0.15)) {
                            paragraphMode.toggle()
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: paragraphMode ? "text.alignleft" : "list.bullet")
                                .font(.system(size: 10.5, weight: .medium))
                            Text(paragraphMode ? "段落聚合" : "逐句明细")
                                .font(.system(size: 11.5, weight: .medium))
                        }
                        .foregroundStyle(AearTheme.secondaryInk(scheme))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(AearTheme.neutralPillFill(scheme), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help(paragraphMode ? "当前按发言人段落聚合阅读，点击切换为逐句时间轴明细" : "当前为逐句时间轴明细，点击切回段落聚合阅读")
                }

                Label("点击时间回听原声", systemImage: "waveform")
                    .font(.system(size: 12))
                    .foregroundStyle(AearTheme.secondaryInk(scheme))
            }
            .padding(.top, 16)

            if isTranscriptExpanded {
                LazyVStack(alignment: .leading, spacing: 6) {
                    if paragraphMode {
                        ForEach(turns) { turn in
                            TimelineTurnRow(
                                turn: turn,
                                transcript: transcript,
                                attendees: attendees,
                                speakers: speakers,
                                hasSelfVoiceprint: hasSelfVoiceprint,
                                userAliases: userAliases,
                                nowPlayingID: nowPlayingID,
                                isPlayerPlaying: isPlayerPlaying,
                                isPlayerSingleSentence: isPlayerSingleSentence,
                                onTagTurn: { onTagTarget(.turn(turn.segments)) },
                                onEnrollSelf: onEnrollSelf
                            )
                        }
                    } else {
                        ForEach(meta.conversation.segments) { segment in
                            TimelineSentenceRow(
                                segment: segment,
                                transcript: transcript,
                                conversation: meta.conversation,
                                attendees: attendees,
                                speakers: speakers,
                                hasSelfVoiceprint: hasSelfVoiceprint,
                                userAliases: userAliases,
                                isPlaying: nowPlayingID == segment.id,
                                isPlayerPlaying: isPlayerPlaying,
                                isPlayerSingleSentence: isPlayerSingleSentence,
                                onTagSegment: { onTagTarget(.segment(segment)) },
                                onEnrollSelf: onEnrollSelf
                            )
                        }
                    }
                }
                .padding(.top, 2)
            }
        }
    }

    private var sectionDivider: some View {
        Rectangle()
            .fill(AearTheme.hairline(scheme))
            .frame(height: 1)
            .padding(.top, 18)
    }

    private func saveAnnotation() {
        transcript.addNote(annotationDraft, conversationStartMS: meta.conversation.startMS)
        annotationDraft = ""
        isAnnotating = false
    }

    private func shortTime(_ ms: Int64) -> String {
        String(DayTime.clockString(forMS: ms).prefix(5))
    }

    private func copyText(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func exportMarkdown(_ meta: ConversationItemMeta) {
        let dayKey = conversationDay
        let sanitizedTitle = meta.displayTitle
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "\(dayKey)-\(sanitizedTitle.isEmpty ? "会议纪要" : sanitizedTitle).md"
        panel.prompt = "导出"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let content = transcript.formatFullConversationMarkdown(meta)
        try? content.write(to: url, atomically: true, encoding: .utf8)
    }
}

// MARK: - Live & Standalone Notes & Empty Panes

private struct LiveDetailPane: View {
    @Environment(\.colorScheme) private var scheme
    @ObservedObject var recorder: RecorderController
    @ObservedObject var live: LiveTranscriptState
    let transcript: TranscriptController
    @ObservedObject var copilot: CopilotCoordinator
    @State private var copied = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 10) {
                    RecordingDot(status: recorder.status, size: 8)
                    Text("实时转写中")
                        .font(AearFont.heroTitle)
                    TahoeTagPill(text: "实时双语", style: .orange)
                    Spacer()

                    Button {
                        let count = transcript.copyRecent(minutes: 5)
                        copied = count > 0
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { copied = false }
                    } label: {
                        Label(copied ? "已复制" : "复制近 5 分钟", systemImage: copied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(AearTheme.ceruleanInk(scheme))
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .background(AearTheme.ceruleanTintFill(scheme), in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Button {
                        copilot.toggleHUD()
                    } label: {
                        Label(copilot.isHUDVisible ? "隐藏耳返" : "打开耳返副驾", systemImage: "waveform")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .background(AearTheme.cerulean, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }

                Text("封块或挂断后自动精校并生成结构化纪要与待办。")
                    .font(.system(size: 13))
                    .foregroundStyle(AearTheme.secondaryInk(scheme))
                    .padding(.top, 6)

                Rectangle()
                    .fill(AearTheme.hairline(scheme))
                    .frame(height: 1)
                    .padding(.vertical, 18)

                LazyVStack(alignment: .leading, spacing: 10) {
                    let rawTurns = live.utterances.map { item in
                        CopilotTurn(
                            id: item.id.uuidString,
                            startMS: item.startMS,
                            endMS: max(item.startMS, item.endMS),
                            role: item.track == .me ? .me : item.track == .peer ? .peer : .mixed,
                            text: item.text,
                            translatedText: item.translatedText,
                            isFinal: item.isFinal,
                            speakerName: item.speakerName,
                            speakerOrigin: item.speakerOrigin
                        )
                    }
                    let coalesced = TranscriptTurnGrouper.coalesceCopilotTurns(rawTurns, maxPauseMS: 4_500, maxChars: 240)
                    if coalesced.isEmpty {
                        Text("正在监听麦克风 / 通话声音，开口后 1–2 秒内会逐句显示在这里…")
                            .font(AearFont.body)
                            .foregroundStyle(AearTheme.secondaryInk(scheme))
                            .padding(.top, 12)
                    } else {
                        ForEach(coalesced) { item in
                            let roleLabel: String = {
                                if let name = item.speakerName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
                                    return name
                                }
                                switch item.role {
                                case .me: return "我"
                                case .peer: return "对方"
                                case .mixed: return "现场"
                                }
                            }()
                            HStack(alignment: .top, spacing: 12) {
                                Text(DayTime.clockString(forMS: item.startMS))
                                    .font(AearFont.mono)
                                    .foregroundStyle((item.isFinal && item.draftTail == nil) ? AearTheme.secondaryInk(scheme) : AearTheme.ceruleanInk(scheme))
                                    .frame(width: 72, alignment: .leading)
                                    .padding(.top, 2)

                                VStack(alignment: .leading, spacing: 4) {
                                    Text(roleLabel)
                                        .font(.system(size: 13.5, weight: .semibold))
                                        .foregroundStyle(item.role == .me ? AearTheme.ceruleanInk(scheme) : Color.primary)

                                    Group {
                                        if let tail = item.draftTail, !tail.isEmpty {
                                            Text(item.text).foregroundStyle(Color.primary)
                                                + Text(TranscriptTurnGrouper.paragraphJoinPrefix(after: item.text) + tail)
                                                    .foregroundStyle(AearTheme.ceruleanInk(scheme))
                                        } else {
                                            Text(item.text)
                                                .foregroundStyle(item.isFinal ? Color.primary : AearTheme.ceruleanInk(scheme))
                                        }
                                    }
                                    .font(AearFont.body)
                                    .lineSpacing(4)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)

                                    if let translated = item.translatedText, !translated.isEmpty {
                                        Text(translated)
                                            .font(AearFont.callout)
                                            .foregroundStyle(AearTheme.secondaryInk(scheme))
                                            .lineSpacing(3.5)
                                            .textSelection(.enabled)
                                    }
                                }
                            }
                            .padding(.vertical, 6)
                        }
                    }
                }
            }
            .frame(maxWidth: 880, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 38)
            .padding(.top, 26)
            .padding(.bottom, 36)
        }
    }
}

private struct StandaloneNotesDetailPane: View {
    @Environment(\.colorScheme) private var scheme
    let notes: [NoteRecord]
    let transcript: TranscriptController

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 10) {
                    Text("我的速记")
                        .font(AearFont.heroTitle)
                    TahoeTagPill(text: "\(notes.count) 条", style: .neutral)
                    Spacer()
                    Button {
                        transcript.openQuickNote()
                    } label: {
                        Label("记一条", systemImage: "square.and.pencil")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(AearTheme.cerulean, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }

                Rectangle()
                    .fill(AearTheme.hairline(scheme))
                    .frame(height: 1)
                    .padding(.vertical, 18)

                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(notes.enumerated()), id: \.element.id) { index, note in
                        HStack(alignment: .firstTextBaseline, spacing: 12) {
                            Text(DayTime.clockString(forMS: note.createdMS))
                                .font(AearFont.mono)
                                .foregroundStyle(AearTheme.secondaryInk(scheme))
                                .frame(width: 72, alignment: .leading)
                            Text(note.text)
                                .font(AearFont.body)
                                .textSelection(.enabled)
                            Spacer()
                            Button {
                                transcript.deleteNote(note)
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 12))
                                    .foregroundStyle(AearTheme.secondaryInk(scheme))
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.vertical, 12)

                        if index < notes.count - 1 {
                            Rectangle().fill(AearTheme.hairline(scheme)).frame(height: 1)
                        }
                    }
                }
            }
            .frame(maxWidth: 880, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 38)
            .padding(.top, 26)
            .padding(.bottom, 36)
        }
    }
}

private struct TimelineEmptyMessage: View {
    @Environment(\.colorScheme) private var scheme
    let inlineFilter: String
    let readiness: TranscriptController.Readiness
    let isToday: Bool
    @ObservedObject var copilot: CopilotCoordinator

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: inlineFilter.isEmpty ? "waveform" : "magnifyingglass")
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(AearTheme.cerulean.opacity(0.6))
            if !inlineFilter.isEmpty {
                Text("当天没有包含「\(inlineFilter)」的内容")
                    .font(AearFont.body)
                    .foregroundStyle(AearTheme.secondaryInk(scheme))
            } else if readiness == .ready {
                Text(isToday ? "接入通话或开始录音后，纪要与原话会按场次出现在这里" : "这一天没有转写文字")
                    .font(AearFont.body)
                    .foregroundStyle(AearTheme.secondaryInk(scheme))
                if isToday {
                    Button {
                        copilot.toggleHUD()
                    } label: {
                        Label(copilot.isHUDVisible ? "防投屏耳返已开启" : "打开防投屏耳返（⌥⌘E）", systemImage: "eye.slash")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(AearTheme.ceruleanInk(scheme))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(AearTheme.ceruleanTintFill(scheme), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 4)
                }
            } else {
                Text("录音先存着，中文语音识别就绪后会自动转写")
                    .font(AearFont.body)
                    .foregroundStyle(AearTheme.secondaryInk(scheme))
            }
        }
        .padding()
    }
}

// MARK: - Grouped Speaker Turn Paragraph Row (Feishu / Otter / Granola UX)

private struct TimelineTurnRow: View {
    @Environment(\.colorScheme) private var scheme
    let turn: TranscriptSpeakerTurn
    let transcript: TranscriptController
    let attendees: [String]
    let speakers: [SpeakerRecord]
    let hasSelfVoiceprint: Bool
    let userAliases: [String]
    let nowPlayingID: Int64?
    let isPlayerPlaying: Bool
    let isPlayerSingleSentence: Bool
    let onTagTurn: () -> Void
    let onEnrollSelf: () -> Void

    @State private var isHovered = false

    private var primary: SegmentRecord { turn.primarySegment }
    private var isSelfTurn: Bool { turn.isSelf }

    private var activePlayingSegment: SegmentRecord? {
        guard let nowPlayingID else { return nil }
        return turn.segments.first(where: { $0.id == nowPlayingID })
            ?? turn.backchannels.first(where: { $0.id == nowPlayingID })
    }

    private var isPlayingTurn: Bool { activePlayingSegment != nil }

    private var hasTranslation: Bool {
        turn.joinedTranslatedText != nil
    }

    private var hasAIRefined: Bool {
        turn.segments.contains(where: \.isAIRefined)
    }

    private var mentionsMe: Bool {
        guard !isSelfTurn, !userAliases.isEmpty else { return false }
        return SelfMentionDetector.mentionsSelf(in: turn.joinedDisplayText, aliases: userAliases) != nil
    }

    private var looksLikeQuestionToMe: Bool {
        guard !isSelfTurn else { return false }
        let text = turn.joinedDisplayText
        return mentionsMe && (text.contains("？") || text.contains("?") || text.contains("吗") || text.contains("吧"))
    }

    private var paragraphAttributedText: AttributedString {
        var combined = AttributedString()
        var previousRaw = ""
        for seg in turn.segments {
            let trimmed = seg.displayText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if !previousRaw.isEmpty {
                if TranscriptTurnGrouper.isIncompleteClauseEnding(previousRaw), previousRaw.last == "。" {
                    if let lastIdx = combined.characters.indices.last {
                        combined.replaceSubrange(lastIdx..<combined.endIndex, with: AttributedString("，"))
                    }
                } else {
                    let sep = TranscriptTurnGrouper.paragraphJoinPrefix(after: previousRaw)
                    if !sep.isEmpty {
                        combined.append(AttributedString(sep))
                    }
                }
            }
            var slice = AttributedString(trimmed)
            if nowPlayingID == seg.id {
                slice.foregroundColor = AearTheme.ceruleanInk(scheme)
                slice.backgroundColor = AearTheme.cerulean.opacity(scheme == .dark ? 0.24 : 0.13)
            }
            combined.append(slice)
            previousRaw = trimmed
        }
        return combined
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Button {
                transcript.play(primary)
            } label: {
                Text(DayTime.clockString(forMS: turn.startMS))
                    .font(AearFont.mono)
                    .foregroundStyle(isPlayingTurn ? AearTheme.ceruleanInk(scheme) : AearTheme.secondaryInk(scheme))
                    .monospacedDigit()
                    .frame(width: 72, alignment: .leading)
                    .padding(.top, 2)
            }
            .buttonStyle(.plain)
            .help("从这段开始连续播放")

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    turnSpeakerHeaderControl

                    if primary.speakerSource == .auto && primary.displaySpeaker != nil {
                        Text("声纹自动认出")
                            .font(.system(size: 11.5))
                            .foregroundStyle(AearTheme.secondaryInk(scheme).opacity(0.85))
                    }

                    if looksLikeQuestionToMe {
                        TahoeTagPill(text: "问你的", style: .blue)
                    }
                    if mentionsMe {
                        TahoeTagPill(text: "点名我", style: .orange)
                    }
                    if hasTranslation {
                        TahoeTagPill(text: "EN 同传", style: .neutral)
                    }
                    if hasAIRefined {
                        Image(systemName: "sparkles")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(AearTheme.cerulean.opacity(0.75))
                            .help("本段含 AI 融合纠错内容")
                    }

                    Spacer(minLength: 4)

                    if isHovered || isPlayingTurn {
                        if turn.segments.count > 1 {
                            HStack(spacing: 4) {
                                ForEach(Array(turn.segments.prefix(4))) { seg in
                                    let active = nowPlayingID == seg.id
                                    Button {
                                        transcript.play(seg)
                                    } label: {
                                        Text(String(DayTime.clockString(forMS: seg.startMS).suffix(5)))
                                            .font(.system(size: 10.5, weight: active ? .semibold : .regular, design: .monospaced))
                                            .foregroundStyle(active ? AearTheme.ceruleanInk(scheme) : AearTheme.secondaryInk(scheme))
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1.5)
                                            .background(
                                                active ? AearTheme.ceruleanTintFill(scheme) : AearTheme.neutralPillFill(scheme),
                                                in: Capsule()
                                            )
                                    }
                                    .buttonStyle(.plain)
                                    .help("跳转到 \(DayTime.clockString(forMS: seg.startMS))：\(seg.displayText.prefix(24))")
                                }
                            }
                        } else {
                            Button {
                                transcript.play(primary, onlyThis: true)
                            } label: {
                                Image(systemName: isPlayingTurn && isPlayerSingleSentence && isPlayerPlaying
                                      ? "speaker.wave.2.fill" : "play.circle")
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundStyle(AearTheme.cerulean)
                            }
                            .buttonStyle(.plain)
                            .help("单独听这一句")
                        }
                    }
                }

                Text(paragraphAttributedText)
                    .font(.system(size: 14.5))
                    .foregroundStyle(.primary)
                    .lineSpacing(4.5)
                    .multilineTextAlignment(.leading)
                    .textSelection(.enabled)

                if let translation = turn.joinedTranslatedText {
                    Text(translation)
                        .font(AearFont.callout)
                        .foregroundStyle(AearTheme.secondaryInk(scheme))
                        .lineSpacing(3.5)
                        .multilineTextAlignment(.leading)
                        .textSelection(.enabled)
                        .accessibilityLabel("中文译文，\(translation)")
                }

                if !turn.backchannels.isEmpty {
                    HStack(spacing: 6) {
                        Image(systemName: "bubble.left")
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(AearTheme.secondaryInk(scheme).opacity(0.7))
                        ForEach(turn.backchannels) { bc in
                            let bcActive = nowPlayingID == bc.id
                            let bcSpeaker = bc.displaySpeaker ?? "对方"
                            Button {
                                transcript.play(bc, onlyThis: true)
                            } label: {
                                Text("\(bcSpeaker)：\(bc.displayText)")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(bcActive ? AearTheme.ceruleanInk(scheme) : AearTheme.secondaryInk(scheme).opacity(0.85))
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(
                                        bcActive ? AearTheme.ceruleanTintFill(scheme) : AearTheme.subtleFill(scheme),
                                        in: Capsule()
                                    )
                            }
                            .buttonStyle(.plain)
                            .help("插话附和（\(DayTime.clockString(forMS: bc.startMS))），点击单独回听")
                        }
                    }
                    .padding(.top, 2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .background(
            isPlayingTurn
                ? AearTheme.ceruleanTintFill(scheme).opacity(0.65)
                : (isHovered ? AearTheme.subtleFill(scheme).opacity(0.7) : Color.clear),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .contentShape(Rectangle())
        .onTapGesture { transcript.play(primary) }
        .onHover { inside in
            if isHovered != inside { isHovered = inside }
        }
        .id(turn.id)
        .contextMenu {
            Button("从这段开始连续播放") { transcript.play(primary) }
            if turn.segments.count == 1 {
                Button("单独听这一句") { transcript.play(primary, onlyThis: true) }
            } else {
                Menu("跳转到段内单句播放") {
                    ForEach(turn.segments) { seg in
                        Button("[\(DayTime.clockString(forMS: seg.startMS))] \(seg.displayText.prefix(24))") {
                            transcript.play(seg)
                        }
                    }
                }
            }
            Divider()
            Button("拷贝整段话") { copyText(turn.joinedDisplayText) }
            Button("拷贝带时间戳的原话") { copyText(TranscriptController.formatTurn(turn)) }
            Divider()
            Menu("标记这段说话人") {
                turnSpeakerMenuItems
            }
        }
    }

    @ViewBuilder
    private var turnSpeakerHeaderControl: some View {
        if let speaker = primary.displaySpeaker {
            Menu {
                if primary.speakerSource == .auto {
                    Button("确认是「\(speaker)」") {
                        for seg in turn.segments { transcript.confirmSuggestion(for: seg) }
                    }
                    Divider()
                }
                turnSpeakerMenuItems
            } label: {
                Text(speaker)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(isSelfTurn ? AearTheme.ceruleanInk(scheme) : Color.primary)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(primary.speakerSource == .auto ? "声纹自动认出，点击确认或修改这段说话人" : "点击修改这段说话人")
        } else if let suggested = primary.suggestedSpeaker {
            HStack(spacing: 4) {
                Menu {
                    turnSpeakerMenuItems
                } label: {
                    Text("\(suggested)?")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(AearTheme.secondaryInk(scheme))
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)

                Button {
                    for seg in turn.segments { transcript.confirmSuggestion(for: seg) }
                } label: {
                    Image(systemName: "checkmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(AearTheme.pineGreenInk(scheme))
                        .frame(width: 16, height: 16)
                        .background(AearTheme.pineGreenTintFill(scheme), in: Circle())
                }
                .buttonStyle(.plain)
                .help("确认是「\(suggested)」")
            }
            .padding(.leading, 8)
            .padding(.trailing, 4)
            .padding(.vertical, 2)
            .background(AearTheme.neutralPillFill(scheme), in: Capsule())
            .fixedSize()
        } else if isHovered || isPlayingTurn {
            Menu {
                turnSpeakerMenuItems
            } label: {
                Label("标注说话人", systemImage: "person.crop.circle.badge.plus")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(AearTheme.secondaryInk(scheme))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(AearTheme.neutralPillFill(scheme), in: Capsule())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
        }
    }

    private var turnSpeakerMenuItems: some View {
        SpeakerMenuItems(
            attendees: attendees,
            speakers: speakers,
            hasSelfVoiceprint: hasSelfVoiceprint,
            onAssign: { speaker in
                transcript.assignSpeaker(speaker, toSegments: turn.segments)
            },
            onEnrollSelf: onEnrollSelf,
            onEnsureAttendee: { attendee in
                transcript.assignSpeaker(transcript.ensureSpeaker(named: attendee), toSegments: turn.segments)
            },
            onCreateNew: onTagTurn
        )
    }

    private func copyText(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

// MARK: - Two-Column Transcript Sentence Row (`.speech` in `dir-3.html`)

private struct TimelineSentenceRow: View {
    @Environment(\.colorScheme) private var scheme
    let segment: SegmentRecord
    let transcript: TranscriptController
    let conversation: Conversation
    let attendees: [String]
    let speakers: [SpeakerRecord]
    let hasSelfVoiceprint: Bool
    let userAliases: [String]
    let isPlaying: Bool
    let isPlayerPlaying: Bool
    let isPlayerSingleSentence: Bool
    let onTagSegment: () -> Void
    let onEnrollSelf: () -> Void

    @State private var isHovered = false

    private var isSelfSegment: Bool {
        segment.speakerID == "spk_self" || segment.displaySpeaker == "我"
    }

    private var hasTranslation: Bool {
        !(segment.translatedText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    private var mentionsMe: Bool {
        guard !isSelfSegment, !userAliases.isEmpty else { return false }
        return SelfMentionDetector.mentionsSelf(in: segment.displayText, aliases: userAliases) != nil
    }

    private var looksLikeQuestionToMe: Bool {
        guard !isSelfSegment else { return false }
        let text = segment.displayText
        return mentionsMe && (text.contains("？") || text.contains("?") || text.contains("吗") || text.contains("吧"))
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            // Left column: 72pt monospace timestamp
            Button {
                transcript.play(segment)
            } label: {
                Text(DayTime.clockString(forMS: segment.startMS))
                    .font(AearFont.mono)
                    .foregroundStyle(isPlaying ? AearTheme.ceruleanInk(scheme) : AearTheme.secondaryInk(scheme))
                    .monospacedDigit()
                    .frame(width: 72, alignment: .leading)
                    .padding(.top, 2)
            }
            .buttonStyle(.plain)
            .help("从这句开始连续播放")

            // Right column: speaker + semantic tags header + speech text + optional translation
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    speakerHeaderControl

                    if segment.speakerSource == .auto && segment.displaySpeaker != nil {
                        Text("声纹自动认出")
                            .font(.system(size: 11.5))
                            .foregroundStyle(AearTheme.secondaryInk(scheme).opacity(0.85))
                    }

                    if looksLikeQuestionToMe {
                        TahoeTagPill(text: "问你的", style: .blue)
                    }
                    if mentionsMe {
                        TahoeTagPill(text: "点名我", style: .orange)
                    }
                    if hasTranslation {
                        TahoeTagPill(text: "EN 同传", style: .neutral)
                    }
                    if segment.isAIRefined {
                        Image(systemName: "sparkles")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(AearTheme.cerulean.opacity(0.75))
                            .help("AI 已融合纠错 · 原始转写：\(segment.text)")
                    }

                    Spacer(minLength: 4)

                    if isHovered || (isPlaying && isPlayerSingleSentence) {
                        Button {
                            transcript.play(segment, onlyThis: true)
                        } label: {
                            Image(systemName: isPlaying && isPlayerSingleSentence && isPlayerPlaying
                                  ? "speaker.wave.2.fill" : "play.circle")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(AearTheme.cerulean)
                        }
                        .buttonStyle(.plain)
                        .help("单独听这一句")
                    }
                }

                Text(segment.displayText)
                    .font(.system(size: 14.5))
                    .foregroundStyle(.primary)
                    .lineSpacing(4)
                    .multilineTextAlignment(.leading)
                    .textSelection(.enabled)

                if let translation = segment.translatedText?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !translation.isEmpty {
                    Text(translation)
                        .font(AearFont.callout)
                        .foregroundStyle(AearTheme.secondaryInk(scheme))
                        .lineSpacing(3.5)
                        .multilineTextAlignment(.leading)
                        .textSelection(.enabled)
                        .accessibilityLabel("中文译文，\(translation)")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            isPlaying
                ? AearTheme.ceruleanTintFill(scheme).opacity(0.8)
                : (isHovered ? AearTheme.subtleFill(scheme).opacity(0.75) : Color.clear),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .contentShape(Rectangle())
        .onTapGesture { transcript.play(segment) }
        .onHover { inside in
            if isHovered != inside { isHovered = inside }
        }
        .id(segment.id)
        .contextMenu {
            Button("单独听这一句") { transcript.play(segment, onlyThis: true) }
            Button("从这句开始播放") { transcript.play(segment) }
            Divider()
            if segment.speakerSource == .auto, let speaker = segment.displaySpeaker {
                Button("确认是「\(speaker)」") { transcript.confirmSuggestion(for: segment) }
            } else if let suggested = segment.suggestedSpeaker {
                Button("确认是「\(suggested)」") { transcript.confirmSuggestion(for: segment) }
                Button("不是「\(suggested)」") { transcript.rejectSuggestion(for: segment) }
            }
            Button("拷贝这句话") { copyText(segment.displayText) }
            Button("拷贝带时间戳的原话") { copyText(TranscriptController.formatSegment(segment)) }
            if segment.isAIRefined {
                Button("拷贝原始转写") { copyText(segment.text) }
                Button("还原为原始转写") { transcript.revertRefinement(for: segment) }
            }
            Divider()
            Menu("标记说话人") {
                segmentSpeakerMenuItems
            }
        }
    }

    @ViewBuilder
    private var speakerHeaderControl: some View {
        if let speaker = segment.displaySpeaker {
            Menu {
                if segment.speakerSource == .auto {
                    Button("确认是「\(speaker)」") { transcript.confirmSuggestion(for: segment) }
                    Divider()
                }
                segmentSpeakerMenuItems
            } label: {
                Text(speaker)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(isSelfSegment ? AearTheme.ceruleanInk(scheme) : Color.primary)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(segment.speakerSource == .auto ? "声纹自动认出，点击确认或修改说话人" : "点击修改说话人")
        } else if let suggested = segment.suggestedSpeaker {
            HStack(spacing: 4) {
                Menu {
                    segmentSpeakerMenuItems
                } label: {
                    Text("\(suggested)?")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(AearTheme.secondaryInk(scheme))
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)

                Button {
                    transcript.confirmSuggestion(for: segment)
                } label: {
                    Image(systemName: "checkmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(AearTheme.pineGreenInk(scheme))
                        .frame(width: 16, height: 16)
                        .background(AearTheme.pineGreenTintFill(scheme), in: Circle())
                }
                .buttonStyle(.plain)
                .help("确认是「\(suggested)」")

                Button {
                    transcript.rejectSuggestion(for: segment)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 16, height: 16)
                        .background(Color.primary.opacity(0.06), in: Circle())
                }
                .buttonStyle(.plain)
                .help("不是「\(suggested)」")
            }
            .padding(.leading, 8)
            .padding(.trailing, 4)
            .padding(.vertical, 2)
            .background(AearTheme.neutralPillFill(scheme), in: Capsule())
            .fixedSize()
        } else if isHovered || isPlaying {
            Menu {
                segmentSpeakerMenuItems
            } label: {
                Label("标注说话人", systemImage: "person.crop.circle.badge.plus")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(AearTheme.secondaryInk(scheme))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(AearTheme.neutralPillFill(scheme), in: Capsule())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
        }
    }

    private var segmentSpeakerMenuItems: some View {
        SpeakerMenuItems(
            attendees: attendees,
            speakers: speakers,
            hasSelfVoiceprint: hasSelfVoiceprint,
            onAssign: { speaker in
                transcript.assignSpeaker(speaker, to: segment)
            },
            onEnrollSelf: onEnrollSelf,
            onEnsureAttendee: { attendee in
                transcript.assignSpeaker(transcript.ensureSpeaker(named: attendee), to: segment)
            },
            onCreateNew: onTagSegment
        )
    }

    private func copyText(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

private struct SpeakerMenuItems: View {
    let attendees: [String]
    let speakers: [SpeakerRecord]
    let hasSelfVoiceprint: Bool
    let onAssign: (SpeakerRecord?) -> Void
    let onEnrollSelf: () -> Void
    let onEnsureAttendee: (String) -> Void
    let onCreateNew: () -> Void

    var body: some View {
        Button("标记为「我」") {
            let selfSpeaker = speakers.first(where: { $0.isSelf })
            if let selfSpeaker {
                onAssign(selfSpeaker)
            } else {
                onEnrollSelf()
            }
        }
        if !hasSelfVoiceprint {
            Button("念一段话，录入「我」的声纹…") {
                onEnrollSelf()
            }
        }
        if !attendees.isEmpty {
            Divider()
            Section("本场日历参会人") {
                ForEach(attendees, id: \.self) { attendee in
                    Button(attendee) {
                        onEnsureAttendee(attendee)
                    }
                }
            }
        }
        ForEach(speakers.filter { !$0.isSelf && !attendees.contains($0.name) }) { speaker in
            Button(speaker.name) {
                onAssign(speaker)
            }
        }
        Divider()
        Button("新建说话人…") {
            onCreateNew()
        }
        Button("清除说话人标记") {
            onAssign(nil)
        }
    }
}

/// Compact banner shown only when speech recognition needs attention.
struct ReadinessBanner: View {
    @Environment(\.colorScheme) private var scheme
    @ObservedObject var transcript: TranscriptController

    var body: some View {
        Group {
            switch transcript.readiness {
            case .ready, .checking:
                EmptyView()
            case .missingModel:
                banner("还没有安装中文离线语音模型，录音暂时无法转写") {
                    Button("立即下载语言包") { transcript.installModel() }
                        .buttonStyle(.borderedProminent)
                        .tint(AearTheme.cerulean)
                        .controlSize(.small)
                }
            case .installing(let progress):
                banner("正在下载中文语音模型（\(Int(progress * 100))%）…") {
                    ProgressView(value: progress).frame(width: 140)
                }
            case .notAllowed:
                banner("耳返尚未获得语音识别权限，请在「系统设置 › 隐私与安全性 › 语音识别」开启") {
                    HStack(spacing: 8) {
                        Button("打开系统设置") { Self.openSpeechSettings() }.controlSize(.small)
                        Button("重新检查") { transcript.start() }.controlSize(.small)
                    }
                }
            case .unavailable(let reason):
                banner(reason) { EmptyView() }
            }
        }
    }

    private func banner<Actions: View>(_ text: String, @ViewBuilder actions: () -> Actions) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "info.circle.fill")
                .foregroundStyle(AearTheme.cerulean)
            Text(text)
                .font(AearFont.callout)
                .foregroundStyle(.primary)
            Spacer()
            actions()
        }
        .padding(.horizontal, 38)
        .padding(.vertical, 9)
        .background(AearTheme.ceruleanTintFill(scheme).opacity(0.65))
    }

    static func openSpeechSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_SpeechRecognition") {
            NSWorkspace.shared.open(url)
        }
    }
}
