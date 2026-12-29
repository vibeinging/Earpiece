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
                WorkspaceForm(coordinator: coordinator, profile: editing) { edit(nil) }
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

                if let notice = coordinator.notice {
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
        HStack(spacing: 7) {
            HStack(spacing: 6) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 23, height: 23)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))

                Text("耳返")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(.primary)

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
                .help("已开启 macOS 系统级窗口防捕获；若使用桌面全屏共享，建议先在会议预览确认")
            }

            Spacer(minLength: 4)

            if editing == nil && coordinator.sourcePreview == nil {
                TahoeSegmentedControl(
                    options: [
                        .init(value: HUDTab.teleprompter, title: "实时提词", showDot: coordinator.hasUnreadInsight),
                        .init(value: HUDTab.chat, title: "问 AI"),
                    ],
                    selection: Binding(
                        get: { coordinator.activeTab },
                        set: { coordinator.selectTab($0) }
                    ),
                    compact: true,
                    equalWidth: false
                ) { tab in
                    coordinator.selectTab(tab)
                }
            }

            HStack(spacing: 2) {
                RoundControl(icon: "minus", title: "收起耳返", action: coordinator.toggleCollapse)
                RoundControl(icon: "xmark", title: "隐藏耳返 ⌥⌘E", action: coordinator.hideHUD)
            }
        }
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

    @ViewBuilder
    private var teleprompterView: some View {
        if coordinator.hasActiveInsight {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 12) {
                    if !insight.focus.isEmpty || !insight.subtext.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Image(systemName: "viewfinder")
                                    .font(.system(size: 13.5, weight: .semibold))
                                    .foregroundStyle(.primary)
                                Text("焦点与潜台词")
                                    .font(.system(size: 14.5, weight: .semibold))
                            }
                            if !insight.focus.isEmpty {
                                Text(insight.focus)
                                    .font(.system(size: 14))
                                    .foregroundStyle(.primary)
                                    .lineSpacing(3.5)
                            }
                            if !insight.subtext.isEmpty {
                                Text(insight.subtext)
                                    .font(.system(size: 13.5))
                                    .foregroundStyle(AearTheme.secondaryInk(scheme))
                                    .lineSpacing(3.5)
                            }
                        }
                        .textSelection(.enabled)
                    }

                    evidenceBlock

                    repliesBlock

                    if !insight.interjectionCue.isEmpty {
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: "clock")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(AearTheme.secondaryInk(scheme))
                                .padding(.top, 2)
                            (Text("插话时机　").fontWeight(.semibold) + Text(insight.interjectionCue))
                                .font(.system(size: 13.5))
                                .foregroundStyle(scheme == .dark ? Color.white.opacity(0.78) : Color(red: 0.263, green: 0.306, blue: 0.376))
                                .lineSpacing(3)
                        }
                    }

                    captionsSection
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 14)
            }
        } else {
            VStack(alignment: .leading, spacing: 10) {
                captionsSection
                    .frame(maxHeight: .infinity)
                Text(insight.isStreaming ? "正在整理接话建议…" : "听到问题或被点名时，耳返会在这里实时给出接话台词与查证出处。")
                    .font(.system(size: 12.5))
                    .foregroundStyle(AearTheme.secondaryInk(scheme))
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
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
                    .font(.system(size: 14))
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
        VStack(spacing: 10) {
            ForEach(Array(insight.replies.prefix(2).enumerated()), id: \.offset) { index, reply in
                let isHovered = hoveredReply == index
                Button { copy(reply.primaryText) } label: {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text(reply.stance)
                                .font(.system(size: 13, weight: .semibold))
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
                            .font(.system(size: 14.5))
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
                    .padding(.vertical, 11)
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
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    Button {
                        coordinator.openCitation(item, query: query)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: item.contains(".") ? "chevron.left.forwardslash.chevron.right" : "doc.text")
                                .font(.system(size: 10.5, weight: .medium))
                            Text(item)
                                .font(.system(size: 12, design: item.contains(".") ? .monospaced : .default))
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .foregroundStyle(AearTheme.secondaryInk(scheme))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(
                            scheme == .dark ? Color.white.opacity(0.08) : Color.white.opacity(0.78),
                            in: Capsule()
                        )
                        .overlay(
                            Capsule().strokeBorder(
                                scheme == .dark ? Color.white.opacity(0.12) : Color(red: 0.149, green: 0.224, blue: 0.322).opacity(0.11),
                                lineWidth: 1
                            )
                        )
                    }
                    .buttonStyle(.plain)
                    .help("点击查看出处：\(item)")
                }
            }
        }
    }

    private var captionsSection: some View {
        let expanded = coordinator.isTranscriptExpanded
        return VStack(alignment: .leading, spacing: 6) {
            if coordinator.hasActiveInsight {
                Rectangle()
                    .fill(scheme == .dark ? Color.white.opacity(0.09) : Color(red: 0.208, green: 0.294, blue: 0.388).opacity(0.11))
                    .frame(height: 1)
                    .padding(.bottom, 2)
            }

            HStack {
                Text("实时字幕")
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
                RoundControl(
                    icon: expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                    title: expanded ? "收起字幕" : "展开字幕"
                ) {
                    coordinator.setTranscriptExpanded(!expanded)
                }
            }

            if coordinator.liveTurns.isEmpty {
                Text("等待发言…")
                    .font(.system(size: 13.5))
                    .foregroundStyle(AearTheme.secondaryInk(scheme))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 7) {
                        ForEach(coordinator.liveTurns) { line in
                            captionLine(line)
                        }
                    }
                    .textSelection(.enabled)
                }
                .defaultScrollAnchor(.bottom)
                .frame(height: coordinator.hasActiveInsight ? (expanded ? 190 : 108) : nil)
            }
        }
    }

    private func captionLine(_ line: CopilotTurn) -> some View {
        let name = line.speakerName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let label = name.isEmpty ? (line.role == .me ? "我" : line.role == .peer ? "对方" : "现场") : name
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(line.role == .me ? AearTheme.ceruleanInk(scheme) : .primary)
                .lineLimit(1)
            VStack(alignment: .leading, spacing: 2.5) {
                Text(line.text)
                    .font(.system(size: 13.5))
                    .foregroundStyle(.primary.opacity(line.isFinal ? 1 : 0.68))
                    .lineSpacing(3)
                if let translation = line.translatedText, !translation.isEmpty {
                    Text(translation)
                        .font(.system(size: 13))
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
        "代码或文档里这块怎么写的？",
        "帮我总结目前共识与分歧",
        "帮我拟一句得体的回复",
    ]

    private var chatView: some View {
        VStack(spacing: 0) {
            if coordinator.chatMessages.isEmpty {
                Spacer(minLength: 16)
                VStack(alignment: .leading, spacing: 10) {
                    Text("随时结合刚才的对话与代码向耳返提问")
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
                        AgentToolTraceView(steps: message.toolSteps, isStreaming: message.isStreaming)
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
                        Text(message.text)
                            .font(.system(size: 14))
                            .foregroundStyle(.primary)
                            .lineSpacing(4.5)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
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
                .font(.system(size: 13.5))
                .focused($focused)
                .onSubmit { coordinator.sendChatMessage() }

            Button(action: coordinator.triggerManualAssist) {
                HStack(spacing: 3) {
                    if insight.isStreaming {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "wand.and.stars")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    Text("帮我接话")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .foregroundStyle(AearTheme.ceruleanInk(scheme))
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(AearTheme.ceruleanTintFill(scheme), in: Capsule())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help("立刻根据最近对话生成接话建议")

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

@MainActor
private struct WorkspaceForm: View {
    @Environment(\.colorScheme) private var scheme
    @ObservedObject var coordinator: CopilotCoordinator
    @State var profile: CopilotWorkspaceProfile
    let close: () -> Void
    @State private var meetings: [ConversationSummaryRecord] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("会前备战工作区").font(.title3.bold())
            TextField("工作区名称", text: $profile.name)
                .padding(10)
                .background(AearTheme.subtleFill(scheme), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            TextField("本场目标或底牌", text: $profile.sessionGoal, axis: .vertical)
                .lineLimit(2...4)
                .padding(10)
                .background(AearTheme.subtleFill(scheme), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            Button("添加项目文件夹…", action: chooseFolders)
                .buttonStyle(.bordered)
            Text("查证时，相关文件片段和会议内容会发送给已配置的模型。")
                .font(.caption).foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(profile.folderPaths, id: \.self) { path in
                        HStack {
                            Text(path).lineLimit(1).truncationMode(.middle).help(path)
                            Spacer()
                            Button { profile.folderPaths.removeAll { $0 == path } } label: {
                                Image(systemName: "minus.circle")
                            }.buttonStyle(.plain)
                        }
                    }
                    Divider()
                    Text("置顶近期会议").font(AearFont.calloutMedium)
                    if meetings.isEmpty { Text("近 90 天暂无会议纪要").foregroundStyle(.secondary) }
                    ForEach(meetings) { meeting in
                        let key = "\(meeting.day)#\(meeting.conversationStartMS)"
                        Toggle(isOn: Binding(get: { profile.pinnedMeetingKeys.contains(key) }, set: { selected in
                            profile.pinnedMeetingKeys.removeAll { $0 == key }
                            if selected { profile.pinnedMeetingKeys.append(key) }
                        })) {
                            Text("\(meeting.day)  \(meeting.title)")
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Spacer()
                Button("取消", action: close)
                Button("保存并启用") {
                    coordinator.saveWorkspaceProfile(profile)
                    if coordinator.notice == nil { close() }
                }.buttonStyle(.borderedProminent)
                    .tint(AearTheme.cerulean)
                    .disabled(profile.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if let notice = coordinator.notice { Text(notice).foregroundStyle(AearTheme.coralAmber) }
        }
        .textFieldStyle(.plain)
        .task { meetings = await coordinator.recentMeetings() }
    }

    private func chooseFolders() {
        let picker = NSOpenPanel()
        picker.canChooseDirectories = true
        picker.canChooseFiles = false
        picker.allowsMultipleSelection = true
        picker.sharingType = .none
        picker.level = .modalPanel
        guard picker.runModal() == .OK else { return }
        for url in picker.urls where !profile.folderPaths.contains(url.path) {
            profile.folderPaths.append(url.path)
        }
    }
}

/// Compact collapsible tool execution trace for the Mini-Pi Agent Loop inside `#chat`.
@MainActor
private struct AgentToolTraceView: View {
    @Environment(\.colorScheme) private var scheme
    let steps: [CopilotToolStep]
    let isStreaming: Bool
    @State private var expanded = false

    private var activeStep: CopilotToolStep? {
        steps.last(where: { $0.status == .running })
    }

    private var errorCount: Int {
        steps.filter { $0.status == .error }.count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.easeOut(duration: 0.16)) { expanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    if let running = activeStep {
                        ProgressView().controlSize(.mini)
                        Text(runningLabel(running))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(AearTheme.ceruleanInk(scheme))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if steps.count > 1 {
                            Text("第 \(steps.count) 步")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(AearTheme.secondaryInk(scheme))
                        }
                    } else {
                        Image(systemName: errorCount > 0 ? "exclamationmark.circle" : "checkmark.circle.fill")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(errorCount > 0 ? AearTheme.coralInk(scheme) : AearTheme.pineGreenInk(scheme))
                        Text(isStreaming ? "已查证 \(steps.count) 步，正在组织回答…" : "已自主查证 \(steps.count) 步")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(AearTheme.secondaryInk(scheme))
                    }
                    Spacer(minLength: 4)
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(AearTheme.secondaryInk(scheme))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5.5)
                .background(
                    scheme == .dark ? Color.white.opacity(0.07) : Color.white.opacity(0.72),
                    in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(
                            scheme == .dark ? Color.white.opacity(0.10) : Color(red: 0.149, green: 0.224, blue: 0.322).opacity(0.09),
                            lineWidth: 1
                        )
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expanded {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(steps) { step in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Image(systemName: iconName(for: step.toolName))
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(stepColor(step))
                                .frame(width: 14)

                            Text(step.toolName)
                                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.primary)

                            if !step.argumentSummary.isEmpty {
                                Text(step.argumentSummary)
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .foregroundStyle(AearTheme.secondaryInk(scheme))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }

                            Spacer(minLength: 4)

                            if step.status == .running {
                                ProgressView().controlSize(.mini)
                            } else {
                                if !step.resultSummary.isEmpty {
                                    Text(step.resultSummary)
                                        .font(.system(size: 11))
                                        .foregroundStyle(step.status == .error ? AearTheme.coralInk(scheme) : AearTheme.secondaryInk(scheme))
                                        .lineLimit(1)
                                }
                                if let ms = step.durationMS {
                                    Text("\(ms)ms")
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(AearTheme.secondaryInk(scheme).opacity(0.75))
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(
                    scheme == .dark ? Color.white.opacity(0.045) : Color.white.opacity(0.55),
                    in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                )
            }
        }
    }

    private func runningLabel(_ step: CopilotToolStep) -> String {
        if step.argumentSummary.isEmpty {
            return "正在执行 \(step.toolName)…"
        }
        return "正在 \(step.toolName) · \(step.argumentSummary)"
    }

    private func iconName(for tool: String) -> String {
        switch tool {
        case "read": return "doc.text"
        case "grep": return "magnifyingglass"
        case "find": return "doc.text.magnifyingglass"
        case "ls": return "folder"
        case "git": return "arrow.triangle.branch"
        case "search_meetings": return "waveform.badge.magnifyingglass"
        case "read_meeting": return "text.bubble"
        default: return "wrench"
        }
    }

    private func stepColor(_ step: CopilotToolStep) -> Color {
        switch step.status {
        case .running: return AearTheme.ceruleanInk(scheme)
        case .succeeded: return AearTheme.pineGreenInk(scheme)
        case .error: return AearTheme.coralInk(scheme)
        }
    }
}
