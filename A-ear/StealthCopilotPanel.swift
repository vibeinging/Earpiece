import AearCore
import AppKit
import SwiftUI

@MainActor
final class StealthCopilotPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    static func makeStealthPanel(contentRect: NSRect) -> NSPanel {
        let panel = StealthCopilotPanel(contentRect: contentRect, styleMask: [.borderless, .nonactivatingPanel],
                                        backing: .buffered, defer: false)
        panel.sharingType = .none
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        return panel
    }

    override func cancelOperation(_ sender: Any?) {
        if firstResponder is NSTextView {
            makeFirstResponder(nil)
        } else {
            super.cancelOperation(sender)
        }
    }
}

private struct RoundControl: View {
    @Environment(\.colorScheme) private var scheme
    let icon: String
    let title: String
    var active: Bool = false
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(active ? AearTheme.cerulean : (hovered ? Color.primary : AearTheme.secondaryInk(scheme)))
                .frame(width: 26, height: 26)
                .background(
                    hovered ? Color.primary.opacity(scheme == .dark ? 0.12 : 0.06) : Color.clear,
                    in: Circle()
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
        .onHover { hovered = $0 }
    }
}

/// Pure Tahoe Spatial Glass stealth HUD (`#hud` in `dir-3.html`):
/// Optical Liquid Glass floating panel with `实时提词` + `问 AI` Agent Chat,
/// zero muddy card walls, elevated white script cards, and docked pill composer.
@MainActor
struct CopilotHUD: View {
    @ObservedObject var coordinator: CopilotCoordinator
    @Environment(\.colorScheme) private var scheme
    @FocusState private var focused: Bool
    @State private var editing: CopilotWorkspaceProfile?
    @State private var copied: String?
    @State private var copyReset: Task<Void, Never>?
    @State private var hoveredReply: Int?

    private var insight: CopilotInsightSnapshot { coordinator.insight }
    private var collapsed: Bool { coordinator.isHUDCollapsed }
    private var meeting: MeetingParticipantSnapshot { coordinator.participantSnapshot }

    var body: some View {
        Group {
            if collapsed {
                collapsedCapsule
                    .tahoeLiquidGlassCapsule()
            } else {
                expandedPanel
                    .tahoeLiquidGlass(cornerRadius: 26)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .tint(AearTheme.cerulean)
        .onDisappear { copyReset?.cancel() }
    }

    // MARK: - Collapsed Mini Capsule (`#hud.mini`)

    private var collapsedCapsule: some View {
        HStack(spacing: 8) {
            Button(action: coordinator.toggleCollapse) {
                HStack(spacing: 8) {
                    Image(nsImage: NSApp.applicationIconImage)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 22, height: 22)
                        .clipShape(RoundedRectangle(cornerRadius: 5.5, style: .continuous))

                    if coordinator.mentionBannerText != nil {
                        TahoeTagPill(text: "点到你了", style: .orange)
                    } else {
                        Text(collapsedTitle)
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                    }

                    if coordinator.hasUnreadInsight {
                        Circle()
                            .fill(AearTheme.cerulean)
                            .frame(width: 6, height: 6)
                    }

                    Spacer(minLength: 2)

                    Image(systemName: "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(AearTheme.secondaryInk(scheme))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("展开防投屏耳返")

            RoundControl(icon: "xmark", title: "隐藏耳返 ⌥⌘E", action: coordinator.hideHUD)
        }
        .padding(.leading, 10)
        .padding(.trailing, 7)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var collapsedTitle: String {
        if let speaker = meeting.activeSpeakerName, !speaker.isEmpty {
            return "耳返 · 正在讲话：\(speaker)"
        }
        if coordinator.inCall {
            return "耳返 · 通话监听中"
        }
        return "耳返 · 实时副驾"
    }

    // MARK: - Expanded Liquid Glass Panel

    private var expandedPanel: some View {
        VStack(spacing: 0) {
            header
                .padding(.horizontal, 16)
                .padding(.top, 13)
                .padding(.bottom, 10)

            if let source = coordinator.sourcePreview {
                preview(source)
                    .padding(.horizontal, 18)
                    .padding(.bottom, 16)
            } else if let editing {
                WorkspaceProfileEditorView(coordinator: coordinator, profile: editing, stealthOpenPanel: true) { edit(nil) }
                    .padding(.horizontal, 18)
                    .padding(.bottom, 16)
            } else {
                callStrip
                    .padding(.horizontal, 18)
                    .padding(.bottom, 10)

                Rectangle()
                    .fill(scheme == .dark ? Color.white.opacity(0.09) : Color(red: 0.208, green: 0.294, blue: 0.388).opacity(0.11))
                    .frame(height: 1)
                    .padding(.horizontal, 18)

                if coordinator.activeTab == .chat, let notice = coordinator.notice {
                    Text(notice)
                        .font(.system(size: 12))
                        .foregroundStyle(AearTheme.coralInk(scheme))
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 18)
                        .padding(.top, 8)
                }

                if coordinator.activeTab == .chat {
                    chatView
                } else {
                    teleprompterView
                }

                composer
                    .padding(.horizontal, 14)
                    .padding(.top, 6)
                    .padding(.bottom, 14)
            }
        }
    }

    // MARK: - Header (`#head`)

    private var header: some View {
        HStack(spacing: 4) {
            HStack(spacing: 6) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 23, height: 23)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))

                Text("耳返")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(.primary)

                Divider().frame(width: 1, height: 14).padding(.horizontal, 2)
                automationSwitch("自动提词", enabled: coordinator.autoPromptEnabled,
                                 help: "根据对方的发言自动查资料、给出回复建议",
                                 update: { coordinator.setAutoPromptEnabled($0) })
                automationSwitch("自动翻译", enabled: coordinator.autoTranslateEnabled,
                                 help: "将对方的英语发言翻译成中文，暂停时保留原话和已有译文",
                                 update: { coordinator.setAutoTranslateEnabled($0) })
                    .padding(.leading, 4)
            }
            .fixedSize()

            Spacer(minLength: 2)

            if editing == nil && coordinator.sourcePreview == nil {
                let chat = coordinator.activeTab == .chat
                Button { coordinator.selectTab(chat ? .teleprompter : .chat) } label: {
                    HStack(spacing: 3) {
                        if chat { Image(systemName: "chevron.left").font(.system(size: 9, weight: .semibold)) }
                        Text(chat ? "会中" : "问 AI")
                        if chat && coordinator.hasUnreadInsight {
                            Circle().fill(AearTheme.pineGreenInk(scheme)).frame(width: 5, height: 5)
                        }
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: 52, height: 26)
                    .background(AearTheme.neutralPillFill(scheme), in: Capsule())
                }
                .buttonStyle(.plain)
                .help(chat ? "返回会中字幕和提词" : "向耳返提问")
            }

            HStack(spacing: 2) {
                RoundControl(icon: "minus", title: "收起耳返", action: coordinator.toggleCollapse)
                RoundControl(icon: "xmark", title: "隐藏耳返 ⌥⌘E", action: coordinator.hideHUD)
            }
        }
    }

    private func automationSwitch(_ title: String, enabled: Bool, help: String,
                                  update: @escaping @MainActor @Sendable (Bool) -> Void) -> some View {
        let unavailable = coordinator.automationUnavailable
        let on = enabled && unavailable == nil
        return Toggle(isOn: Binding(get: { on }, set: update)) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(on ? AearTheme.pineGreenInk(scheme) : AearTheme.secondaryInk(scheme))
        }
        .toggleStyle(.switch)
        .controlSize(.mini)
        // The panel floats above the active call without taking keyboard focus.
        .environment(\.appearsActive, true)
        .tint(Color(red: 0.10, green: 0.73, blue: 0.50))
        .disabled(unavailable != nil)
        .help(unavailable ?? help)
    }

    private var sharingProtection: some View {
        HStack(spacing: 3.5) {
            Image(systemName: "checkmark.shield")
                .font(.system(size: 10.5, weight: .semibold))
            Text("防投屏")
                .font(.system(size: 11.5, weight: .medium))
        }
        .foregroundStyle(scheme == .dark ? Color.white.opacity(0.78) : Color(red: 0.239, green: 0.314, blue: 0.420))
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background(
            scheme == .dark ? Color.white.opacity(0.09) : Color(red: 0.933, green: 0.953, blue: 0.980),
            in: Capsule()
        )
        .overlay(
            Capsule().strokeBorder(
                scheme == .dark ? Color.white.opacity(0.14) : Color(red: 0.839, green: 0.886, blue: 0.949),
                lineWidth: 1
            )
        )
        .help("已开启系统窗口防捕获。共享整个桌面时，请先在会议预览中确认。")
    }

    // MARK: - Call & Workspace Context Strip (`#call`)

    private var callStrip: some View {
        let profile = coordinator.activeProfile
        let fileCount = coordinator.activeBrief.map { " · \($0.indexedFileCount)" } ?? ""
        let language = coordinator.peerLanguageMode
        return HStack(spacing: 6) {
            if coordinator.inCall || !meeting.participants.isEmpty {
                HStack(spacing: 5) {
                    Image(systemName: "waveform")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(coordinator.isRecording ? AearTheme.coralAmber : AearTheme.secondaryInk(scheme))
                    Text(callStatusSummary)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(AearTheme.secondaryInk(scheme))
                        .lineLimit(1)
                }
                .help(([meeting.meetingTitle ?? meeting.appDisplayName].compactMap { $0 } + meeting.participants).joined(separator: " · "))
            } else {
                Menu {
                    Button("不绑定工作区") { coordinator.selectWorkspaceProfile(nil) }
                    ForEach(coordinator.workspaceProfiles) { item in
                        Button(item.name) { coordinator.selectWorkspaceProfile(item.id) }
                    }
                    Divider()
                    if let profile {
                        Button("编辑当前工作区…") { edit(profile) }
                    }
                    Button("新建备战工作区…") { edit(CopilotWorkspaceProfile(name: "")) }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "folder")
                            .font(.system(size: 11, weight: .medium))
                        Text((profile?.name ?? "选择备战工作区") + fileCount)
                            .font(.system(size: 12, weight: .medium))
                            .lineLimit(1)
                    }
                    .foregroundStyle(AearTheme.secondaryInk(scheme))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .help(coordinator.sessionGoal.isEmpty ? "选择或新建会前备战工作区" : coordinator.sessionGoal)
            }

            sharingProtection.fixedSize()

            if coordinator.isIndexingWorkspace {
                ProgressView().controlSize(.mini)
            }

            Spacer(minLength: 4)

            if let banner = coordinator.mentionBannerText {
                Button(action: coordinator.dismissMentionBanner) {
                    TahoeTagPill(text: "点到你了", style: .orange)
                }
                .buttonStyle(.plain)
                .help("\(banner)（点击清除）")
            } else {
                if coordinator.inCall && !meeting.accessibilityAuthorized {
                    Button("开启发言人识别", action: coordinator.requestAccessibilityForSpeakers)
                        .buttonStyle(.plain)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(AearTheme.ceruleanInk(scheme))
                }

                if coordinator.inCall || !meeting.participants.isEmpty {
                    Menu {
                        Button("不绑定工作区") { coordinator.selectWorkspaceProfile(nil) }
                        ForEach(coordinator.workspaceProfiles) { item in
                            Button(item.name) { coordinator.selectWorkspaceProfile(item.id) }
                        }
                        Divider()
                        if let profile {
                            Button("编辑「\(profile.name)」…") { edit(profile) }
                        }
                        Button("新建备战工作区…") { edit(CopilotWorkspaceProfile(name: "")) }
                    } label: {
                        Image(systemName: "folder")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(profile != nil ? AearTheme.ceruleanInk(scheme) : AearTheme.secondaryInk(scheme))
                            .frame(width: 22, height: 22)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .help(profile.map { "备战工作区：\($0.name)\(fileCount)" } ?? "挂载备战工作区")
                }

                AudioQuickSetupMenu(controller: coordinator.recorder) {
                    HStack(spacing: 4) {
                        Image(systemName: coordinator.recorder.isEffectiveCallMicMuted ? "mic.slash.fill" : "mic.fill")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(
                                coordinator.recorder.hasAudioRoutingWarning
                                    ? Color.orange
                                    : (coordinator.recorder.isEffectiveCallMicMuted ? AearTheme.coralAmber : AearTheme.ceruleanInk(scheme))
                            )
                        Image(systemName: coordinator.recorder.isSystemAudioActive ? "headphones" : "speaker.wave.2")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(AearTheme.secondaryInk(scheme))
                        Text(coordinator.recorder.isEffectiveCallMicMuted ? "闭麦" : "音频")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(AearTheme.secondaryInk(scheme))
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(
                        coordinator.recorder.hasAudioRoutingWarning
                            ? Color.orange.opacity(0.14)
                            : AearTheme.neutralPillFill(scheme).opacity(0.8),
                        in: Capsule()
                    )
                }
                .fixedSize()
                .help("麦克风：\(coordinator.recorder.displayedInputName)\n外放：\(coordinator.recorder.displayedOutputName)\n点击自动检测或快捷切换")

                Menu {
                    ForEach(PeerLanguageMode.allCases, id: \.self) { mode in
                        Button(mode.displayName) { coordinator.setPeerLanguageMode(mode) }
                    }
                } label: {
                    Text(language == .chinese ? "中文" : language == .english ? "EN 同传" : "中 / EN")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(AearTheme.secondaryInk(scheme))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(AearTheme.neutralPillFill(scheme).opacity(0.8), in: Capsule())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("切换对方语言与同传模式")
            }
        }
    }

    private var callStatusSummary: String {
        var parts: [String] = []
        if let app = meeting.appDisplayName, !app.isEmpty {
            parts.append(app)
        }
        if let speaker = meeting.activeSpeakerName, !speaker.isEmpty {
            parts.append("正在讲话：\(speaker)")
        }
        if !meeting.participants.isEmpty {
            parts.append("\(meeting.participants.count) 人")
        }
        return parts.isEmpty ? "通话中" : parts.joined(separator: " · ")
    }

    // MARK: - Teleprompter Tab (`#live`)

    // Keep the live transcript and the composer anchored while the assistant
    // responds. Both reading areas can scroll independently on smaller displays.
    private var teleprompterView: some View {
        GeometryReader { area in
            let searching = !insight.activeSearchStatus.isEmpty
            let captionsHeight = min(coordinator.isTranscriptExpanded ? 230.0 : 138.0,
                                     area.size.height * (coordinator.isTranscriptExpanded ? 0.64 : 0.43))
            VStack(spacing: 0) {
                captionsSection
                    .frame(height: captionsHeight)
                Divider()
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 12) {
                        if let notice = coordinator.notice {
                            Text(notice)
                                .font(.system(size: 13))
                                .foregroundStyle(AearTheme.coralInk(scheme))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if !insight.focus.isEmpty || !insight.subtext.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(alignment: .firstTextBaseline, spacing: 9) {
                                    Text("对话焦点")
                                        .font(.system(size: 13.5, weight: .semibold))
                                        .foregroundStyle(AearTheme.secondaryInk(scheme))
                                        .fixedSize()
                                    if !insight.focus.isEmpty {
                                        Text(insight.focus)
                                            .font(.system(size: 15, weight: .medium))
                                            .lineSpacing(3)
                                            .lineLimit(searching ? 1 : nil)
                                            .help(insight.focus)
                                    }
                                }
                                if !insight.subtext.isEmpty {
                                    Text(insight.subtext)
                                        .font(.system(size: 14))
                                        .foregroundStyle(AearTheme.secondaryInk(scheme))
                                        .lineSpacing(3)
                                        .lineLimit(searching ? 1 : nil)
                                }
                            }
                            .textSelection(.enabled)
                        }
                        if searching {
                            HStack(spacing: 10) {
                                ProgressView().controlSize(.small)
                                // Tool names and raw arguments are for diagnostics only.
                                Text("正在查询本地资料…")
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundStyle(AearTheme.pineGreenInk(scheme))
                                    .lineLimit(2)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 14)
                            .background(AearTheme.pineGreenInk(scheme).opacity(0.10),
                                        in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                        }
                        evidenceBlock
                        if !insight.replies.isEmpty { repliesBlock }
                        if !insight.interjectionCue.isEmpty {
                            HStack(alignment: .firstTextBaseline, spacing: 7) {
                                Image(systemName: "clock")
                                Text(insight.interjectionCue)
                            }
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(AearTheme.secondaryInk(scheme))
                            .accessibilityLabel("插话时机，\(insight.interjectionCue)")
                        }
                        if !coordinator.hasActiveInsight && !searching && coordinator.notice == nil {
                            HStack(spacing: 8) {
                                if insight.isStreaming {
                                    Image(systemName: "waveform")
                                    Text("正在整理接话建议…")
                                } else if let reason = coordinator.automationUnavailable {
                                    Image(systemName: "info.circle")
                                    Text(reason)
                                } else if !coordinator.autoPromptEnabled {
                                    Image(systemName: "pause.circle")
                                    Text("自动提词已暂停，字幕继续更新。")
                                } else {
                                    Image(systemName: "waveform")
                                    Text("听到问题时，耳返会自动查资料，给你回复建议。")
                                }
                            }
                            .font(.system(size: 14))
                            .foregroundStyle(AearTheme.secondaryInk(scheme))
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .padding(.vertical, 14)
                }
                // Bring a new lookup into view after a long reply without
                // changing the user's position in the live transcript.
                .id(searching)
            }
            .padding(.horizontal, 18)
        }
    }

    @ViewBuilder
    private var evidenceBlock: some View {
        if let item = insight.evidence {
            VStack(alignment: .leading, spacing: 7) {
                if item.isFactMismatchWarning {
                    TahoeTagPill(text: "事实出入", style: .orange, symbol: "exclamationmark.triangle")
                } else {
                    HStack(spacing: 5) {
                        Image(systemName: "doc.text.magnifyingglass")
                            .font(.system(size: 12.5, weight: .semibold))
                        Text("本地查证")
                            .font(.system(size: 14, weight: .semibold))
                    }
                }
                Text(item.conclusion)
                    .font(.system(size: 15))
                    .foregroundStyle(.primary)
                    .lineSpacing(3.5)
                    .textSelection(.enabled)
                if !item.citations.isEmpty {
                    citationsRow(item.citations, query: item.query)
                }
            }
        }
    }

    private var repliesBlock: some View {
        VStack(spacing: 9) {
            ForEach(Array(insight.replies.prefix(2).enumerated()), id: \.offset) { index, reply in
                let isHovered = hoveredReply == index
                Button { copy(reply.primaryText) } label: {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text(reply.stance)
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(AearTheme.ceruleanInk(scheme))
                            Spacer()
                            if copied == reply.primaryText {
                                Text("已复制 ✓")
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(AearTheme.pineGreenInk(scheme))
                            } else {
                                Image(systemName: "doc.on.doc")
                                    .font(.system(size: 12))
                                    .foregroundStyle(AearTheme.ceruleanInk(scheme).opacity(0.75))
                            }
                        }
                        Text(reply.primaryText)
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(.primary)
                            .lineSpacing(4)
                            .fixedSize(horizontal: false, vertical: true)
                            .multilineTextAlignment(.leading)
                        if let hint = reply.chineseHint, !hint.isEmpty {
                            Text(hint)
                                .font(.system(size: 12.5))
                                .foregroundStyle(AearTheme.secondaryInk(scheme))
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        scheme == .dark
                            ? Color.white.opacity(isHovered ? 0.11 : 0.075)
                            : Color.white.opacity(isHovered ? 0.98 : 0.88),
                        in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(
                                isHovered
                                    ? AearTheme.cerulean.opacity(0.55)
                                    : (scheme == .dark ? Color.white.opacity(0.10) : Color.white.opacity(0.7)),
                                lineWidth: 1
                            )
                    )
                    .shadow(
                        color: Color(red: 0.14, green: 0.22, blue: 0.34).opacity(scheme == .dark ? 0.22 : 0.07),
                        radius: 4, x: 0, y: 1.5
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("点击复制这段话术")
                .onHover { hoveredReply = $0 ? index : nil }
            }
        }
    }

    private func citationsRow(_ items: [String], query: String) -> some View {
        ChatCitationsRow(items: items) { item in
            coordinator.openCitation(item, query: query)
        }
    }

    private var captionsSection: some View {
        let expanded = coordinator.isTranscriptExpanded
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: "captions.bubble")
                Text("实时字幕")
                Spacer()
                RoundControl(
                    icon: expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                    title: expanded ? "收起字幕" : "展开字幕"
                ) {
                    coordinator.setTranscriptExpanded(!expanded)
                }
            }
            .font(.system(size: 13.5, weight: .semibold))
            .foregroundStyle(AearTheme.secondaryInk(scheme))
            GeometryReader { region in
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 8) {
                        if coordinator.liveTurns.isEmpty {
                            Text("等待发言…")
                                .font(.system(size: 15))
                                .foregroundStyle(AearTheme.secondaryInk(scheme))
                        }
                        ForEach(coordinator.liveTurns) { line in
                            captionLine(line)
                                .contextMenu {
                                    if line.role != .me {
                                        Button("这句怎么回") { coordinator.suggestReply(to: line) }
                                            .disabled(coordinator.automationUnavailable != nil)
                                    }
                                    Button("复制原话") { copy(line.text) }
                                }
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: region.size.height, alignment: .topLeading)
                    .textSelection(.enabled)
                }
                .defaultScrollAnchor(.bottom)
            }
        }
        .padding(.vertical, 9)
    }

    private func captionLine(_ line: CopilotTurn) -> some View {
        let name = line.speakerName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let (roleLabel, roleColor): (String, Color) = switch line.role {
        case .me: ("我", AearTheme.ceruleanInk(scheme))
        case .peer: ("对方", AearTheme.pineGreenInk(scheme))
        case .mixed: ("现场", .primary)
        }
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(name.isEmpty ? roleLabel : name)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(roleColor)
                .lineLimit(1)
                .frame(width: name.isEmpty ? 32 : 68, alignment: .leading)
                .help(name.isEmpty ? roleLabel : name)
            VStack(alignment: .leading, spacing: 2.5) {
                if let tail = line.draftTail, !tail.isEmpty {
                    (
                        Text(line.text)
                            .foregroundStyle(.primary)
                        + Text(TranscriptTurnGrouper.paragraphJoinPrefix(after: line.text) + tail)
                            .foregroundStyle(AearTheme.ceruleanInk(scheme))
                    )
                    .font(.system(size: 15.5, weight: .medium))
                    .lineSpacing(3)
                } else {
                    Text(line.text)
                        .font(.system(size: 15.5, weight: .medium))
                        .foregroundStyle(.primary.opacity(line.isFinal ? 1 : 0.68))
                        .lineSpacing(3)
                }
                if let translation = line.translatedText, !translation.isEmpty {
                    Text(translation)
                        .font(.system(size: 15))
                        .foregroundStyle(AearTheme.secondaryInk(scheme))
                        .lineSpacing(2.5)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, line.mentionsMe ? 7 : 0)
        .padding(.vertical, line.mentionsMe ? 4 : 0)
        .background(line.mentionsMe ? AearTheme.coralTintFill(scheme) : Color.clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    // MARK: - Agent Chat Tab (`#chat`)

    private let quickPrompts = [
        "刚才那个人说的啥意思？",
        "上次会议定的交付时间是什么时候？",
        "帮我总结目前共识与分歧",
        "帮我拟一句得体的回复",
    ]

    private var chatView: some View {
        VStack(spacing: 0) {
            if coordinator.chatMessages.isEmpty {
                Spacer(minLength: 16)
                VStack(alignment: .leading, spacing: 10) {
                    Text("可以根据刚才的对话和已有资料追问")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(AearTheme.secondaryInk(scheme))
                    quickPromptList
                }
                .padding(.horizontal, 18)
                Spacer(minLength: 16)
            } else {
                HStack {
                    Spacer()
                    Button("清空对话", action: coordinator.clearChat)
                        .buttonStyle(.plain)
                        .font(.system(size: 12))
                        .foregroundStyle(AearTheme.secondaryInk(scheme))
                }
                .padding(.horizontal, 18)
                .padding(.top, 8)

                ScrollViewReader { scroll in
                    ScrollView(.vertical, showsIndicators: false) {
                        VStack(alignment: .leading, spacing: 14) {
                            ForEach(coordinator.chatMessages) { message in
                                chatBubble(message)
                            }
                            quickPromptGrid
                                .padding(.top, 4)
                            Color.clear.frame(height: 1).id("chat-bottom")
                        }
                        .padding(.horizontal, 18)
                        .padding(.vertical, 12)
                    }
                    .onChange(of: coordinator.chatMessages.last, initial: true) { _, _ in
                        scroll.scrollTo("chat-bottom", anchor: .bottom)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func chatBubble(_ message: CopilotChatMessage) -> some View {
        Group {
            if message.role == .user {
                HStack {
                    Spacer(minLength: 36)
                    Text(message.text)
                        .font(.system(size: 14))
                        .lineSpacing(3.5)
                        .textSelection(.enabled)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(
                            scheme == .dark ? AearTheme.cerulean.opacity(0.28) : Color(red: 0.898, green: 0.937, blue: 1.0),
                            in: UnevenRoundedRectangle(
                                topLeadingRadius: 18,
                                bottomLeadingRadius: 18,
                                bottomTrailingRadius: 5,
                                topTrailingRadius: 18,
                                style: .continuous
                            )
                        )
                }
            } else {
                VStack(alignment: .leading, spacing: 7) {
                    if !message.toolSteps.isEmpty {
                        AgentToolTraceView(steps: message.toolSteps, isStreaming: message.isStreaming, compact: true)
                    }

                    if message.text.isEmpty && message.isStreaming {
                        if message.toolSteps.isEmpty {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.mini)
                                Text("正在结合会议与本地资料思考…")
                                    .font(.system(size: 13))
                                    .foregroundStyle(AearTheme.secondaryInk(scheme))
                            }
                        }
                    } else {
                        MarkdownMessageView(text: message.text, compact: true)
                    }

                    HStack(spacing: 6) {
                        if !message.citations.isEmpty {
                            citationsRow(message.citations, query: message.retrievalQuery)
                        }
                        if message.isStreaming && !message.text.isEmpty {
                            ProgressView().controlSize(.mini)
                        }
                        Spacer(minLength: 4)
                        if !message.text.isEmpty {
                            RoundControl(
                                icon: copied == message.text ? "checkmark" : "doc.on.doc",
                                title: "复制回答",
                                active: copied == message.text
                            ) {
                                copy(message.text)
                            }
                        }
                    }
                }
            }
        }
    }

    private var quickPromptList: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(quickPrompts, id: \.self) { prompt in
                Button { coordinator.sendChatMessage(prompt) } label: {
                    HStack(spacing: 6) {
                        Text(prompt)
                            .font(.system(size: 13, weight: .medium))
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 10.5, weight: .semibold))
                    }
                    .foregroundStyle(AearTheme.ceruleanInk(scheme))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6.5)
                    .background(
                        scheme == .dark ? Color.white.opacity(0.08) : Color.white.opacity(0.75),
                        in: Capsule()
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var quickPromptGrid: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(quickPrompts, id: \.self) { prompt in
                    Button { coordinator.sendChatMessage(prompt) } label: {
                        Text(prompt)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(AearTheme.ceruleanInk(scheme))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(
                                scheme == .dark ? Color.white.opacity(0.08) : Color.white.opacity(0.72),
                                in: Capsule()
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // MARK: - Docked Pure White Pill Composer (`#ask`)

    private var composer: some View {
        let canSend = !coordinator.chatInputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return HStack(spacing: 7) {
            Image(systemName: "sparkles")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(AearTheme.secondaryInk(scheme))

            TextField("问 AI，关于这场会议…", text: $coordinator.chatInputText)
                .textFieldStyle(.plain)
                .focusEffectDisabled()
                .font(.system(size: 13.5))
                .focused($focused)
                .onSubmit { coordinator.sendChatMessage() }

            if coordinator.isChatStreaming {
                Button { coordinator.stopChat() } label: {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 28, height: 28)
                        .background(AearTheme.coralAmber, in: Circle())
                }
                .buttonStyle(.plain)
                .help("停止当前查证与生成")
            } else {
                Button { coordinator.sendChatMessage() } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 12.5, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 28, height: 28)
                        .background(canSend ? AearTheme.cerulean : AearTheme.cerulean.opacity(0.38), in: Circle())
                }
                .buttonStyle(.plain)
                .disabled(!canSend)
                .help("发送给耳返 AI")
            }
        }
        .padding(.leading, 13)
        .padding(.trailing, 5)
        .frame(height: 40)
        .background(
            scheme == .dark ? Color.white.opacity(0.10) : Color.white.opacity(0.95),
            in: Capsule()
        )
        .overlay(
            Capsule().strokeBorder(
                focused ? AearTheme.cerulean.opacity(0.65) : (scheme == .dark ? Color.white.opacity(0.12) : Color(red: 0.10, green: 0.20, blue: 0.32).opacity(0.08)),
                lineWidth: focused ? 1.5 : 1
            )
        )
        .shadow(
            color: Color(red: 0.09, green: 0.20, blue: 0.32).opacity(scheme == .dark ? 0.24 : 0.07),
            radius: 6, x: 0, y: 1.5
        )
    }

    // MARK: - Citation Preview & Helpers

    private func preview(_ source: CopilotCoordinator.SourcePreview) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                coordinator.dismissSource()
            } label: {
                Label("返回副驾", systemImage: "chevron.left")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(AearTheme.ceruleanInk(scheme))
            }
            .buttonStyle(.plain)

            Text(source.title)
                .font(AearFont.bodySemibold)
                .lineLimit(2)

            ScrollView {
                Text(source.text)
                    .font(source.file == nil ? AearFont.callout : AearFont.mono)
                    .lineSpacing(4)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if let file = source.file {
                Button("在 Finder 中显示") { NSWorkspace.shared.activateFileViewerSelecting([file]) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
    }

    private func edit(_ profile: CopilotWorkspaceProfile?) {
        editing = profile
        coordinator.setEditingWorkspace(profile != nil)
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        guard NSPasteboard.general.setString(text, forType: .string) else { return }
        copied = text
        copyReset?.cancel()
        copyReset = Task {
            do { try await Task.sleep(for: .seconds(1.4)) } catch { return }
            copied = nil
        }
    }
}
