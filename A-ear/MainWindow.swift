import AearCore
import AppKit
import SwiftUI

/// Shared selection model between the Cloud-Mist Sidebar and the Pure Porcelain Document Canvas.
enum TimelineSelection: Equatable {
    case live
    case conversation(Int64)
    case standaloneNotes
}

/// Pure Tahoe Spatial Glass main window (`dir-3`):
/// Unified Cloud-Mist Sidebar (268pt, `#F5F7FA`) + Borderless Pure Porcelain Document Canvas (`#FFFFFF`).
struct MainWindow: View {
    enum Section: Hashable, CaseIterable {
        case records
        case chat
        case todos
        case settings

        var title: String {
            switch self {
            case .records: return "记录与纪要"
            case .chat: return "问 AI"
            case .todos: return "待办清单"
            case .settings: return "备战与设置"
            }
        }

        var symbol: String {
            switch self {
            case .records: return "doc.text"
            case .chat: return "sparkles"
            case .todos: return "checkmark.circle"
            case .settings: return "slider.horizontal.3"
            }
        }
    }

    @Environment(\.colorScheme) private var scheme
    @Binding var section: Section
    let recorder: RecorderController
    let transcript: TranscriptController
    @ObservedObject var copilot: CopilotCoordinator
    let updater: AppUpdateController

    @State private var showGlobalSearch = false
    @State private var timelineSelection: TimelineSelection?
    @State private var inlineFilter = ""
    @State private var showNoiseSnippets = false

    var body: some View {
        HStack(spacing: 0) {
            cloudMistSidebar
                .frame(width: 268)
                .frame(maxHeight: .infinity)
                .background(AearTheme.sidebarBackground(scheme))

            Rectangle()
                .fill(AearTheme.hairline(scheme))
                .frame(width: 1)
                .ignoresSafeArea(.container, edges: .top)

            detailContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(AearTheme.canvasBackground(scheme))
        }
        .ignoresSafeArea(.container, edges: .top)
        .frame(minWidth: 980, minHeight: 640)
        .background(
            Group {
                Button("") { showGlobalSearch = true }
                    .keyboardShortcut("k", modifiers: .command)
                Button("") { section = .chat }
                    .keyboardShortcut("j", modifiers: .command)
            }
            .hidden()
        )
        .sheet(isPresented: $showGlobalSearch) {
            SearchView(
                transcript: transcript,
                search: transcript.search,
                onJumpToTimeline: {
                    showGlobalSearch = false
                    section = .records
                },
                onClose: { showGlobalSearch = false }
            )
            .frame(width: 640, height: 540)
        }
        .onReceive(NotificationCenter.default.publisher(for: RecorderController.openAudioSettingsNotification)) { _ in
            section = .settings
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    // MARK: - Cloud-Mist Sidebar

    private var cloudMistSidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Brand header positioned cleanly below native traffic lights
            HStack(spacing: 9) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 32, height: 32)
                    .clipShape(RoundedRectangle(cornerRadius: 7.5, style: .continuous))

                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text("耳返")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(.primary)
                    Text("Earpiece")
                        .font(AearFont.meta)
                        .foregroundStyle(AearTheme.secondaryInk(scheme))
                }

                Spacer(minLength: 4)

                Button {
                    showGlobalSearch = true
                } label: {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(AearTheme.secondaryInk(scheme))
                        .frame(width: 28, height: 28)
                        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)
                .help("全局搜索全部记录（⌘K）")

                Button {
                    transcript.openQuickNote()
                } label: {
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(AearTheme.secondaryInk(scheme))
                        .frame(width: 28, height: 28)
                        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)
                .help("速记一条想法或要点（⌥⌘N）")
            }
            .padding(.horizontal, 16)
            .padding(.top, 40)
            .padding(.bottom, 16)

            // Primary 3-tab navigation
            VStack(spacing: 3) {
                ForEach(Section.allCases, id: \.self) { item in
                    sidebarNavButton(item)
                }
            }
            .padding(.horizontal, 12)

            // Contextual Day Picker & Meeting Stream
            SidebarMeetingsStream(
                section: $section,
                selection: $timelineSelection,
                inlineFilter: $inlineFilter,
                showNoiseSnippets: $showNoiseSnippets,
                recorder: recorder,
                transcript: transcript
            )
            .padding(.top, 14)

            // Grounded Sidebar Footer
            SidebarFooterStatus(
                recorder: recorder,
                transcript: transcript,
                openSettings: { section = .settings }
            )
        }
    }

    private func sidebarNavButton(_ item: Section) -> some View {
        let selected = section == item
        return Button {
            section = item
        } label: {
            HStack(spacing: 10) {
                Image(systemName: item.symbol)
                    .font(.system(size: 14, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? AearTheme.cerulean : AearTheme.secondaryInk(scheme))
                    .frame(width: 18)
                Text(item.title)
                    .font(.system(size: 14, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? Color.primary : Color.primary.opacity(0.86))
                Spacer()
                if item == .chat && copilot.isAppChatStreaming {
                    ProgressView().controlSize(.mini)
                } else if item == .todos {
                    SidebarTodoNavBadge(todoState: transcript.todoState)
                } else if item == .settings {
                    SidebarUpdateDot(updater: updater)
                }
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 8)
            .background(
                selected ? AearTheme.sidebarSelection(scheme) : Color.clear,
                in: RoundedRectangle(cornerRadius: 9, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Pure Porcelain Detail Canvas

    @ViewBuilder
    private var detailContent: some View {
        switch section {
        case .records:
            TranscriptTimelineView(
                recorder: recorder,
                transcript: transcript,
                copilot: copilot,
                updater: updater,
                selection: $timelineSelection,
                inlineFilter: $inlineFilter,
                openSettings: { section = .settings },
                openSearch: { showGlobalSearch = true },
                onAskMeeting: { meta, day in
                    copilot.setFocusedMeeting(.init(
                        day: day,
                        conversationStartMS: meta.conversation.startMS,
                        title: meta.displayTitle,
                        summary: meta.summary?.summary ?? ""
                    ))
                    section = .chat
                }
            )
        case .chat:
            AppAgentChatView(
                recorder: recorder,
                transcript: transcript,
                copilot: copilot,
                openSettings: { section = .settings },
                onJumpToMeeting: { day, startMS in
                    transcript.jumpToConversation(day: day, conversationStartMS: startMS)
                    section = .records
                }
            )
        case .todos:
            TodoListView(
                transcript: transcript,
                todoState: transcript.todoState,
                onOpenRecords: { section = .records }
            )
        case .settings:
            SettingsPane(controller: recorder, transcript: transcript, copilot: copilot, updater: updater)
        }
    }
}

// MARK: - Sidebar Meetings & Day Stream

private struct SidebarMeetingsStream: View {
    @Environment(\.colorScheme) private var scheme
    @Binding var section: MainWindow.Section
    @Binding var selection: TimelineSelection?
    @Binding var inlineFilter: String
    @Binding var showNoiseSnippets: Bool
    @ObservedObject var recorder: RecorderController
    @ObservedObject var transcript: TranscriptController

    @State private var showFilterField = false

    private var sidebarDays: [DaySummary] {
        let today = DayTime.dayKey(for: Date())
        if transcript.daySummaries.contains(where: { $0.day == today }) {
            return transcript.daySummaries
        }
        let todayStub = DaySummary(
            day: today,
            recordedMS: Int64(recorder.todaySeconds * 1000),
            chunkCount: recorder.chunkCount,
            sentenceCount: 0
        )
        return [todayStub] + transcript.daySummaries
    }

    private var filteredItems: [ConversationItemMeta] {
        let query = inlineFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return transcript.conversationItems }
        return transcript.conversationItems.filter { meta in
            if meta.displayTitle.localizedCaseInsensitiveContains(query)
                || (meta.summary?.summary.localizedCaseInsensitiveContains(query) ?? false) {
                return true
            }
            return meta.conversation.segments.contains {
                $0.displayText.localizedCaseInsensitiveContains(query)
                    || $0.text.localizedCaseInsensitiveContains(query)
                    || ($0.translatedText?.localizedCaseInsensitiveContains(query) ?? false)
                    || ($0.displaySpeaker?.localizedCaseInsensitiveContains(query) ?? false)
            }
        }
    }

    private var substantiveItems: [ConversationItemMeta] {
        filteredItems.filter { !$0.isNoiseSnippet }
    }

    private var noiseItems: [ConversationItemMeta] {
        filteredItems.filter { $0.isNoiseSnippet }
    }

    private var standaloneNotes: [NoteRecord] {
        let query = inlineFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return transcript.standaloneNotes }
        return transcript.standaloneNotes.filter { $0.text.localizedCaseInsensitiveContains(query) }
    }

    private var isTodayUnfiltered: Bool {
        inlineFilter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && transcript.day == DayTime.dayKey(for: Date())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Day header row with instant dropdown switcher + < > arrows + filter toggle
            HStack(spacing: 4) {
                Menu {
                    ForEach(sidebarDays) { summary in
                        Button {
                            transcript.day = summary.day
                            section = .records
                        } label: {
                            let label = "\(TranscriptController.shortDayLabel(for: summary.day))\(summary.recordedMS > 0 ? " · \(compactDuration(summary.recordedMS))" : "")"
                            if summary.day == transcript.day {
                                Label(label, systemImage: "checkmark")
                            } else {
                                Text(label)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(TranscriptController.shortDayLabel(for: transcript.day))
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(AearTheme.secondaryInk(scheme))
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(AearTheme.secondaryInk(scheme).opacity(0.75))
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("切换到其他历史日期")

                if transcript.pending > 0 {
                    Text("转写中 \(transcript.pending)")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(AearTheme.ceruleanInk(scheme))
                } else if transcript.failed > 0 {
                    Button("重试 \(transcript.failed)") {
                        transcript.retryFailed()
                    }
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(AearTheme.coralInk(scheme))
                    .buttonStyle(.plain)
                }

                Spacer(minLength: 2)

                Button { transcript.shiftDay(-1); section = .records } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(AearTheme.secondaryInk(scheme))
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .help("前一天")

                Button { transcript.shiftDay(1); section = .records } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(AearTheme.secondaryInk(scheme))
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .disabled(!transcript.canGoForward)
                .opacity(transcript.canGoForward ? 1 : 0.32)
                .help("后一天")

                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        showFilterField.toggle()
                        if !showFilterField { inlineFilter = "" }
                    }
                } label: {
                    Image(systemName: "line.3.horizontal.decrease")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(!inlineFilter.isEmpty || showFilterField ? AearTheme.cerulean : AearTheme.secondaryInk(scheme))
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .help("筛选当天记录")
            }
            .padding(.horizontal, 14)

            if showFilterField || !inlineFilter.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    TextField("筛选当天记录…", text: $inlineFilter)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13))
                    if !inlineFilter.isEmpty {
                        Button { inlineFilter = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5.5)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .padding(.horizontal, 12)
            }

            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(alignment: .leading, spacing: 4) {
                    if isTodayUnfiltered {
                        SidebarLiveRowGate(
                            recorder: recorder,
                            live: transcript.live,
                            transcript: transcript,
                            isSelected: section == .records && selection == .live,
                            onSelect: {
                                selection = .live
                                section = .records
                            }
                        )
                    }

                    ForEach(substantiveItems) { meta in
                        SidebarMeetingCard(
                            meta: meta,
                            isSelected: section == .records && selection == .conversation(meta.id),
                            onSelect: {
                                selection = .conversation(meta.id)
                                section = .records
                            }
                        )
                    }

                    if !standaloneNotes.isEmpty {
                        Button {
                            selection = .standaloneNotes
                            section = .records
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "pin.fill")
                                    .font(.system(size: 11))
                                    .foregroundStyle(AearTheme.coralAmber)
                                Text("我的速记")
                                    .font(.system(size: 13.5, weight: .medium))
                                Spacer()
                                Text("\(standaloneNotes.count)")
                                    .font(AearFont.meta)
                                    .foregroundStyle(AearTheme.secondaryInk(scheme))
                                    .monospacedDigit()
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9)
                            .background(
                                (section == .records && selection == .standaloneNotes)
                                    ? AearTheme.sidebarSelection(scheme) : Color.clear,
                                in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }

                    if !noiseItems.isEmpty {
                        DisclosureGroup(isExpanded: $showNoiseSnippets) {
                            VStack(spacing: 3) {
                                ForEach(noiseItems) { meta in
                                    SidebarMeetingCard(
                                        meta: meta,
                                        compact: true,
                                        isSelected: section == .records && selection == .conversation(meta.id),
                                        onSelect: {
                                            selection = .conversation(meta.id)
                                            section = .records
                                        }
                                    )
                                }
                            }
                            .padding(.top, 4)
                        } label: {
                            Text("零碎环境片段 (\(noiseItems.count))")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(AearTheme.secondaryInk(scheme))
                        }
                        .padding(.horizontal, 10)
                        .padding(.top, 8)
                    }

                    if substantiveItems.isEmpty && noiseItems.isEmpty && standaloneNotes.isEmpty
                        && (!isTodayUnfiltered || recorder.status != .recording) {
                        Text(inlineFilter.isEmpty ? "当天暂无会议记录" : "无匹配记录")
                            .font(AearFont.meta)
                            .foregroundStyle(AearTheme.secondaryInk(scheme))
                            .padding(.horizontal, 12)
                            .padding(.top, 10)
                            .padding(.bottom, 6)

                        if inlineFilter.isEmpty {
                            let recentOtherDays = sidebarDays.filter { $0.day != transcript.day && ($0.sentenceCount > 0 || $0.recordedMS > 0) }.prefix(8)
                            if !recentOtherDays.isEmpty {
                                Text("近期记录")
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundStyle(AearTheme.secondaryInk(scheme).opacity(0.8))
                                    .padding(.horizontal, 12)
                                    .padding(.top, 10)
                                    .padding(.bottom, 2)

                                ForEach(Array(recentOtherDays)) { summary in
                                    Button {
                                        transcript.day = summary.day
                                        section = .records
                                    } label: {
                                        HStack(spacing: 6) {
                                            Text(TranscriptController.shortDayLabel(for: summary.day))
                                                .font(.system(size: 13, weight: .medium))
                                                .foregroundStyle(.primary.opacity(0.88))
                                            if summary.recordedMS > 0 {
                                                Text("· \(compactDuration(summary.recordedMS))")
                                                    .font(.system(size: 12))
                                                    .foregroundStyle(AearTheme.secondaryInk(scheme))
                                                    .monospacedDigit()
                                            }
                                            Spacer()
                                            if summary.sentenceCount > 0 {
                                                Circle()
                                                    .fill(AearTheme.cerulean.opacity(0.55))
                                                    .frame(width: 5.5, height: 5.5)
                                            }
                                        }
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 7)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 12)
            }
        }
    }

    private func compactDuration(_ ms: Int64) -> String {
        let totalMinutes = Int(ms / 60_000)
        if totalMinutes >= 60 { return "\(totalMinutes / 60)h \(totalMinutes % 60)m" }
        if totalMinutes > 0 { return "\(totalMinutes)m" }
        return "\(max(1, Int(ms / 1000)))s"
    }
}

private struct SidebarLiveRowGate: View {
    @ObservedObject var recorder: RecorderController
    @ObservedObject var live: LiveTranscriptState
    let transcript: TranscriptController
    let isSelected: Bool
    let onSelect: () -> Void

    var body: some View {
        if recorder.status == .recording || !live.isEmpty {
            SidebarLiveRow(
                live: live,
                transcript: transcript,
                isRecording: recorder.status == .recording,
                isSelected: isSelected,
                onSelect: onSelect
            )
        }
    }
}

private struct SidebarLiveRow: View {
    @Environment(\.colorScheme) private var scheme
    @ObservedObject var live: LiveTranscriptState
    let transcript: TranscriptController
    let isRecording: Bool
    let isSelected: Bool
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(isRecording ? AearTheme.coralAmber : AearTheme.cerulean)
                        .frame(width: 7, height: 7)
                    Text(isRecording ? "正在录制 · 实时字幕" : "刚结束的实时片段")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.primary)
                    Spacer()
                }
                Text(live.utterances.last?.text ?? "开口后 1–2 秒内将在此实时显示")
                    .font(AearFont.meta)
                    .foregroundStyle(AearTheme.secondaryInk(scheme))
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                isSelected ? AearTheme.sidebarSelection(scheme) : AearTheme.coralTintFill(scheme).opacity(0.65),
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onAppear { transcript.beginLiveCaptionDemand() }
        .onDisappear { transcript.endLiveCaptionDemand() }
    }
}

private struct SidebarMeetingCard: View {
    @Environment(\.colorScheme) private var scheme
    let meta: ConversationItemMeta
    var compact: Bool = false
    let isSelected: Bool
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: compact ? 3 : 4.5) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("\(shortClock(meta.conversation.startMS)) – \(shortClock(meta.conversation.endMS))")
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(AearTheme.secondaryInk(scheme))
                        .monospacedDigit()
                    Spacer(minLength: 4)
                    Text(DayTime.durationString(ms: meta.conversation.durationMS))
                        .font(.system(size: 11))
                        .foregroundStyle(AearTheme.secondaryInk(scheme).opacity(0.85))
                        .monospacedDigit()
                }

                Text(meta.displayTitle)
                    .font(.system(size: compact ? 13 : 13.5, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(compact ? 1 : 2)
                    .multilineTextAlignment(.leading)

                if !compact {
                    Text(metaSubtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(AearTheme.secondaryInk(scheme))
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, compact ? 7 : 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                isSelected ? AearTheme.sidebarSelection(scheme) : Color.clear,
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var metaSubtitle: String {
        var parts: [String] = []
        if let source = meta.sourceBadge {
            parts.append(source.label)
        } else if meta.isDualTrackCall {
            parts.append("双轨通话")
        } else if meta.meeting != nil {
            parts.append("日历会议")
        }
        let hasTranslation = meta.conversation.segments.contains {
            ($0.translatedText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
        }
        if hasTranslation {
            parts.append("含英文同传")
        }
        if let summary = meta.summary {
            let openCount = summary.actionItems.filter { !$0.isDone }.count
            if openCount > 0 {
                parts.append("\(openCount) 条待办")
            } else if !summary.actionItems.isEmpty {
                parts.append("待办已完成")
            } else {
                parts.append("已出纪要")
            }
        }
        if parts.isEmpty {
            parts.append("\(meta.conversation.segments.count) 句原话")
        }
        return parts.joined(separator: " · ")
    }

    private func shortClock(_ ms: Int64) -> String {
        String(DayTime.clockString(forMS: ms).prefix(5))
    }
}

// MARK: - Grounded Sidebar Footer

private struct SidebarFooterStatus: View {
    @Environment(\.colorScheme) private var scheme
    @ObservedObject var recorder: RecorderController
    @ObservedObject var transcript: TranscriptController
    let openSettings: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Rectangle()
                .fill(AearTheme.hairline(scheme))
                .frame(height: 1)

            if recorder.isSystemAudioActive {
                DualTrackCallMeterBanner(
                    meter: recorder.meter,
                    title: recorder.activeMeeting.map { "\($0.app.displayName)中 · 双轨" } ?? "双轨录制中",
                    isMicMuted: recorder.isEffectiveCallMicMuted,
                    isHardwareMuted: recorder.isHardwareInputMuted && !recorder.isCallMicMuted,
                    onToggleMicMute: { recorder.toggleCallMicMute() },
                    onOpenPrivacy: { recorder.openSystemAudioPrivacySettings() }
                )
            }

            AudioQuickSetupMenu(controller: recorder) {
                HStack(spacing: 6) {
                    Image(systemName: recorder.isEffectiveCallMicMuted ? "mic.slash.fill" : "mic.fill")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(
                            recorder.hasAudioRoutingWarning
                                ? Color.orange
                                : (recorder.isEffectiveCallMicMuted ? AearTheme.coralAmber : AearTheme.ceruleanInk(scheme))
                        )
                    Text(recorder.isEffectiveCallMicMuted ? "已闭麦" : recorder.displayedInputName)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Text("·")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(AearTheme.secondaryInk(scheme).opacity(0.6))

                    Image(systemName: recorder.isSystemAudioActive ? "headphones" : "speaker.wave.2")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(AearTheme.secondaryInk(scheme))
                    Text(recorder.displayedOutputName)
                        .font(.system(size: 11.5))
                        .foregroundStyle(AearTheme.secondaryInk(scheme))
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Spacer(minLength: 2)

                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(AearTheme.secondaryInk(scheme).opacity(0.75))
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(
                    recorder.hasAudioRoutingWarning
                        ? Color.orange.opacity(0.11)
                        : Color.primary.opacity(scheme == .dark ? 0.06 : 0.045),
                    in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                )
                .contentShape(Rectangle())
            }
            .help("麦克风：\(recorder.displayedInputName)\n外放：\(recorder.displayedOutputName)\n点击自动检测或快捷切换")

            HStack(spacing: 8) {
                Button(action: openSettings) {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(engineReadyDotColor)
                                .frame(width: 7, height: 7)
                            Text(engineLabel)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(AearTheme.secondaryInk(scheme))
                                .lineLimit(1)
                        }
                        Text(tracksSummaryLabel)
                            .font(.system(size: 11.5))
                            .foregroundStyle(AearTheme.secondaryInk(scheme).opacity(0.85))
                            .monospacedDigit()
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                let isActive = (recorder.status == .recording || recorder.status == .standby)
                Button {
                    recorder.toggle()
                } label: {
                    Image(systemName: isActive ? "pause.fill" : "play.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(isActive ? Color.primary : Color.white)
                        .frame(width: 28, height: 28)
                        .background(
                            isActive ? AearTheme.sidebarSelection(scheme) : AearTheme.cerulean,
                            in: Circle()
                        )
                }
                .buttonStyle(.plain)
                .help(toggleHelp)
            }
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 14)
    }

    private var engineReadyDotColor: Color {
        if recorder.status == .recording { return AearTheme.coralAmber }
        switch transcript.senseVoiceModelStatus {
        case .ready: return AearTheme.pineGreen
        default:
            return transcript.readiness == .ready ? AearTheme.pineGreen : .orange
        }
    }

    private var engineLabel: String {
        if case .ready = transcript.senseVoiceModelStatus, transcript.asrBackend == .autoSenseVoice {
            return "SenseVoice-Small 本地就绪"
        }
        switch transcript.readiness {
        case .ready: return "离线中文识别已就绪"
        case .checking: return "正在检查语音模型…"
        case .missingModel, .installing: return "离线语音模型未就绪"
        case .notAllowed: return "未授权语音识别"
        case .unavailable: return "语音识别不可用"
        }
    }

    private var tracksSummaryLabel: String {
        if recorder.status == .recording {
            let muteNote = recorder.isEffectiveCallMicMuted ? "（闭麦）" : ""
            return "左轨 · 我\(muteNote)　右轨 · 对方 · \(recorder.todayClockLabel)"
        }
        if recorder.status == .standby {
            return "等待通话中 · 左轨 我 / 右轨 对方"
        }
        return "\(recorder.headline) · 今日 \(recorder.todayClockLabel)"
    }

    private var toggleHelp: String {
        switch recorder.status {
        case .recording:
            return recorder.isManualAdHocRecording ? "结束临时录音并返回监听" : "暂停录音"
        case .standby:
            return "暂停自动通话监听"
        case .idle, .paused, .failed:
            return recorder.settings.recordingMode == .meetingsOnly ? "恢复自动通话监听" : "开始录音"
        }
    }
}

private struct SidebarTodoNavBadge: View {
    @Environment(\.colorScheme) private var scheme
    @ObservedObject var todoState: TodoUIState

    var body: some View {
        let count = todoState.openCount
        if count > 0 {
            Text("\(count)")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(AearTheme.secondaryInk(scheme))
                .monospacedDigit()
        }
    }
}

private struct SidebarUpdateDot: View {
    @ObservedObject var updater: AppUpdateController

    var body: some View {
        if updater.availableRelease != nil {
            Circle()
                .fill(AearTheme.cerulean)
                .frame(width: 7, height: 7)
        }
    }
}

/// Clean Tahoe inline row for toggling the stealth copilot HUD (`⌥⌘E`) in MenuBarPopover.
struct CopilotToggleButton: View {
    @Environment(\.colorScheme) private var scheme
    @ObservedObject var copilot: CopilotCoordinator

    var body: some View {
        Button {
            copilot.toggleHUD()
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "eye.slash")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(copilot.isHUDVisible ? AearTheme.pineGreenInk(scheme) : AearTheme.ceruleanInk(scheme))
                    .frame(width: 26, height: 26)
                    .background(
                        copilot.isHUDVisible ? AearTheme.pineGreenTintFill(scheme) : AearTheme.ceruleanTintFill(scheme),
                        in: Circle()
                    )

                VStack(alignment: .leading, spacing: 1) {
                    Text("防投屏耳返")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.primary)
                    Text(copilot.isHUDVisible ? "隐形副驾已开启 · 屏幕共享不可见" : "点击开启实时提词与问 AI")
                        .font(.system(size: 11.5))
                        .foregroundStyle(AearTheme.secondaryInk(scheme))
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                Text("⌥⌘E")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(AearTheme.secondaryInk(scheme))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(AearTheme.neutralPillFill(scheme), in: RoundedRectangle(cornerRadius: 5, style: .continuous))

                // Visual Tahoe switch pill
                ZStack(alignment: copilot.isHUDVisible ? .trailing : .leading) {
                    Capsule()
                        .fill(copilot.isHUDVisible ? AearTheme.pineGreen : Color.primary.opacity(0.22))
                        .frame(width: 34, height: 20)
                    Circle()
                        .fill(Color.white)
                        .frame(width: 16, height: 16)
                        .shadow(color: .black.opacity(0.14), radius: 1.5, y: 0.5)
                        .padding(2)
                }
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 8)
            .background(AearTheme.subtleFill(scheme), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(AearTheme.hairline(scheme), lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("显示或隐藏防投屏耳返副驾（⌥⌘E）")
    }
}
