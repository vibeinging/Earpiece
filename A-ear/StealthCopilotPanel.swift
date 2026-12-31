import AearCore
import AppKit
import SwiftUI

@MainActor
final class StealthCopilotPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    static func makeStealthPanel(contentRect: NSRect) -> NSPanel {
        let panel = StealthCopilotPanel(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel, .resizable],
            backing: .buffered,
            defer: false
        )
        panel.sharingType = .none
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.minSize = NSSize(width: 360, height: 360)
        panel.maxSize = NSSize(width: 1100, height: 1200)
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

/// The floating panel is normally inactive while the meeting app has focus.
/// Keep the state visible even when macOS grays out inactive system controls.
private struct HUDAutomationSwitchStyle: ToggleStyle {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        let on = configuration.isOn
        let green = scheme == .dark ? Color(red: 0.043, green: 0.588, blue: 0.420) : AearTheme.pineGreen
        let gray = scheme == .dark ? Color(white: 0.37) : Color(white: 0.49)
        Button { configuration.isOn.toggle() } label: {
            HStack(spacing: 6) {
                configuration.label
                Capsule()
                    .fill(on ? green : gray)
                    .frame(width: 36, height: 18)
                    .overlay(alignment: .leading) {
                        Image(systemName: "checkmark")
                            .font(.system(size: 9, weight: .heavy))
                            .foregroundStyle(.white)
                            .frame(width: 19)
                            .opacity(on ? 1 : 0)
                    }
                    .overlay(alignment: .leading) {
                        Circle()
                            .fill(.white)
                            .frame(width: 14, height: 14)
                            .shadow(color: .black.opacity(0.18), radius: 1, y: 0.5)
                            .offset(x: on ? 20 : 2)
                    }
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.14), value: on)
            }
            .frame(height: 26)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(enabled ? 1 : 0.55)
        .accessibilityRepresentation { Toggle(configuration).toggleStyle(.switch) }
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
    @State private var hoveredReplyKey: String?
    @State private var workspaceMenuAnchor = WeakAnchorView()
    @State private var prepInviteDraft = ""
    @State private var isCheatSheetExpanded = true

    private static let historyClock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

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
            } else if coordinator.isShowingPrepSheet {
                meetingPrepInlineView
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

                postCallSummaryBanner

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
        .overlay(alignment: .bottomTrailing) {
            HUDResizeGrip { size in
                coordinator.updateCustomExpandedSize(size, applyToPanel: false)
            }
            .frame(width: 16, height: 16)
            .padding(5)
            .help("拖动调整防窥屏大小")
        }
    }

    @ViewBuilder
    private var postCallSummaryBanner: some View {
        if coordinator.isGeneratingAutoSummary {
            HStack(spacing: 7) {
                ProgressView().controlSize(.mini)
                Text("会议已结束，正在自动生成会议总结…")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(AearTheme.ceruleanInk(scheme))
                    .lineLimit(1)
                Spacer(minLength: 4)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(AearTheme.ceruleanTintFill(scheme), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .padding(.horizontal, 18)
            .padding(.top, 8)
        } else if let summary = coordinator.recentAutoSummary {
            HStack(spacing: 7) {
                Image(systemName: "sparkles")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(AearTheme.pineGreenInk(scheme))
                Text("已生成总结：《\(summary.title)》")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button("查看") {
                    coordinator.openSummaryInMainWindow(summary)
                }
                .buttonStyle(.plain)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(AearTheme.ceruleanInk(scheme))
                .padding(.horizontal, 8)
                .padding(.vertical, 2.5)
                .background(AearTheme.ceruleanTintFill(scheme), in: Capsule())

                Button(action: coordinator.dismissAutoSummary) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(AearTheme.secondaryInk(scheme))
                }
                .buttonStyle(.plain)
                .help("关闭提示")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(
                scheme == .dark ? Color.white.opacity(0.08) : AearTheme.pineGreen.opacity(0.10),
                in: RoundedRectangle(cornerRadius: 11, style: .continuous)
            )
            .padding(.horizontal, 18)
            .padding(.top, 8)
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
        .toggleStyle(HUDAutomationSwitchStyle())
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

    private var workspaceCapsule: some View {
        let profile = coordinator.activeProfile
        let fileCount = coordinator.activeBrief.map { " · \($0.indexedFileCount)" } ?? ""
        return Button(action: popWorkspaceMenu) {
            HStack(spacing: 4.5) {
                Image(systemName: profile != nil ? "folder.fill" : "folder")
                    .font(.system(size: 11, weight: .medium))
                Text((profile?.name ?? "关联工作区") + fileCount)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8.5, weight: .semibold))
                    .opacity(0.7)
            }
            .foregroundStyle(profile != nil ? AearTheme.ceruleanInk(scheme) : AearTheme.secondaryInk(scheme))
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(
                profile != nil
                    ? AearTheme.ceruleanTintFill(scheme)
                    : AearTheme.neutralPillFill(scheme).opacity(0.9),
                in: Capsule()
            )
            .overlay(
                Capsule().strokeBorder(
                    profile != nil
                        ? AearTheme.cerulean.opacity(scheme == .dark ? 0.35 : 0.24)
                        : (scheme == .dark ? Color.white.opacity(0.12) : Color.black.opacity(0.06)),
                    lineWidth: 1
                )
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .background(HUDMenuAnchor(box: workspaceMenuAnchor))
        .fixedSize(horizontal: false, vertical: true)
        .help(profile.map { "当前关联工作区：\($0.name)\(fileCount)（点击切换或更换文件夹）" } ?? "在会议中关联本地代码/文档工作区，方便 AI 实时查证")
    }

    private var audioAndLanguageControls: some View {
        let language = coordinator.peerLanguageMode
        return HStack(spacing: 6) {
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

    private var prepCapsule: some View {
        let ready = coordinator.hasPreparedCheatSheet
        return Button {
            if prepInviteDraft.isEmpty {
                prepInviteDraft = coordinator.activeProfile?.meetingInviteText ?? ""
            }
            coordinator.setShowingPrepSheet(true)
        } label: {
            HStack(spacing: 4) {
                if coordinator.isPreparingMeeting {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: ready ? "checkmark.seal.fill" : "doc.text.magnifyingglass")
                        .font(.system(size: 10.5, weight: .semibold))
                }
                Text(coordinator.isPreparingMeeting ? "备战中…" : (ready ? "已备战" : "邀请备战"))
                    .font(.system(size: 11.5, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(ready ? AearTheme.pineGreenInk(scheme) : AearTheme.secondaryInk(scheme))
            .padding(.horizontal, 8.5)
            .padding(.vertical, 4)
            .background(
                ready
                    ? AearTheme.pineGreenInk(scheme).opacity(scheme == .dark ? 0.22 : 0.12)
                    : AearTheme.neutralPillFill(scheme).opacity(0.9),
                in: Capsule()
            )
            .overlay(
                Capsule().strokeBorder(
                    ready
                        ? AearTheme.pineGreenInk(scheme).opacity(0.32)
                        : (scheme == .dark ? Color.white.opacity(0.12) : Color.black.opacity(0.06)),
                    lineWidth: 1
                )
            )
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help("粘贴腾讯会议 / 飞书会议邀请或飞书·腾讯文档链接，提前生成本场速查卡")
    }

    private var meetingPrepInlineView: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button {
                    coordinator.setShowingPrepSheet(false)
                } label: {
                    Label("返回副驾", systemImage: "chevron.left")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(AearTheme.ceruleanInk(scheme))
                }
                .buttonStyle(.plain)
                Spacer()
                Text("会前智能备战")
                    .font(.system(size: 13.5, weight: .semibold))
            }

            if let cal = coordinator.upcomingCalendarMeeting {
                HStack(spacing: 8) {
                    Image(systemName: "calendar")
                        .foregroundStyle(AearTheme.cerulean)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("检测到日程：\(cal.title)")
                            .font(.system(size: 12.5, weight: .semibold))
                            .lineLimit(1)
                        if !cal.attendees.isEmpty {
                            Text("参会人：\(cal.attendees.prefix(4).joined(separator: "、"))")
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer()
                    Button("一键备战") {
                        coordinator.runMeetingPrep(inviteText: cal.notes, calendarMeeting: cal)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(AearTheme.cerulean)
                    .controlSize(.small)
                    .disabled(coordinator.isPreparingMeeting)
                }
                .padding(10)
                .background(AearTheme.ceruleanTintFill(scheme), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            }

            Text("粘贴腾讯会议 / 飞书邀请，或直接贴飞书·腾讯文档链接（自动识别拉取并关联代码与老会议）：")
                .font(.system(size: 12))
                .foregroundStyle(AearTheme.secondaryInk(scheme))

            TextEditor(text: $prepInviteDraft)
                .font(.system(size: 12.5))
                .scrollContentBackground(.hidden)
                .padding(8)
                .frame(height: 86)
                .background(AearTheme.subtleFill(scheme), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            HStack(spacing: 8) {
                Button {
                    coordinator.runMeetingPrep(inviteText: prepInviteDraft)
                } label: {
                    HStack(spacing: 5) {
                        if coordinator.isPreparingMeeting { ProgressView().controlSize(.mini) }
                        Text(coordinator.isPreparingMeeting ? "正在拉取资料并生成…" : "拉取文档并生成备战卡")
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(AearTheme.cerulean)
                .controlSize(.small)
                .disabled(coordinator.isPreparingMeeting || prepInviteDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                if let msg = coordinator.prepStatusMessage {
                    Text(msg)
                        .font(.system(size: 11.5))
                        .foregroundStyle(AearTheme.secondaryInk(scheme))
                        .lineLimit(2)
                }
                Spacer()
            }

            if coordinator.hasPreparedCheatSheet {
                Divider()
                ScrollView {
                    MarkdownMessageView(text: coordinator.activeCheatSheetMarkdown, compact: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private var callStrip: some View {
        let activeCall = coordinator.inCall || !meeting.participants.isEmpty
        return Group {
            if activeCall {
                VStack(alignment: .leading, spacing: 7) {
                    HStack(spacing: 6) {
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

                        sharingProtection.fixedSize()

                        Spacer(minLength: 4)

                        if let banner = coordinator.mentionBannerText {
                            Button(action: coordinator.dismissMentionBanner) {
                                TahoeTagPill(text: "点到你了", style: .orange)
                            }
                            .buttonStyle(.plain)
                            .fixedSize()
                            .help("\(banner)（点击清除）")
                        }

                        audioAndLanguageControls
                    }

                    HStack(spacing: 6) {
                        workspaceCapsule
                        prepCapsule

                        if coordinator.isIndexingWorkspace {
                            ProgressView().controlSize(.mini)
                        }

                        Spacer(minLength: 4)

                        if coordinator.inCall && !meeting.accessibilityAuthorized {
                            Button("开启发言人识别", action: coordinator.requestAccessibilityForSpeakers)
                                .buttonStyle(.plain)
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(AearTheme.ceruleanInk(scheme))
                                .fixedSize()
                        }
                    }
                }
            } else {
                HStack(spacing: 6) {
                    workspaceCapsule
                    prepCapsule

                    if coordinator.isIndexingWorkspace {
                        ProgressView().controlSize(.mini)
                    }

                    sharingProtection.fixedSize()

                    Spacer(minLength: 4)

                    audioAndLanguageControls
                }
            }
        }
    }

    private func popWorkspaceMenu() {
        guard let anchor = workspaceMenuAnchor.view else { return }
        let menu = NSMenu()
        menu.autoenablesItems = false
        var actions: [HUDMenuAction] = []

        func addItem(_ title: String, state: NSControl.StateValue = .off, handler: @escaping @MainActor () -> Void) {
            let target = HUDMenuAction(handler)
            actions.append(target)
            let item = NSMenuItem(title: title, action: #selector(HUDMenuAction.invoke), keyEquivalent: "")
            item.target = target
            item.state = state
            menu.addItem(item)
        }

        addItem("选择文件夹直接关联…") { [coordinator] in
            coordinator.quickBindWorkspaceFolder()
        }

        if !coordinator.workspaceProfiles.isEmpty {
            menu.addItem(.separator())
            for item in coordinator.workspaceProfiles {
                let selected = item.id == coordinator.activeProfileID
                addItem(item.name, state: selected ? .on : .off) { [coordinator] in
                    coordinator.selectWorkspaceProfile(item.id)
                }
            }
        }

        menu.addItem(.separator())
        if let profile = coordinator.activeProfile {
            addItem("编辑「\(profile.name)」…") { edit(profile) }
            addItem("取消关联工作区") { [coordinator] in
                coordinator.selectWorkspaceProfile(nil)
            }
        }
        addItem("新建备战工作区…") { edit(CopilotWorkspaceProfile(name: "")) }

        // Keep action targets alive for the synchronous tracking loop of NSMenu.popUp.
        withExtendedLifetime(actions) {
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: anchor.bounds.height + 4), in: anchor)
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
            let captionsHeight = min(
                coordinator.isTranscriptExpanded
                    ? max(230.0, area.size.height * 0.48)
                    : max(138.0, area.size.height * 0.28),
                area.size.height * 0.68
            )
            VStack(spacing: 0) {
                captionsSection
                    .frame(height: captionsHeight)
                Divider()
                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: true) {
                        VStack(alignment: .leading, spacing: 12) {
                            Color.clear.frame(height: 0).id("insight-top")
                            if let notice = coordinator.notice {
                                Text(notice)
                                    .font(.system(size: 13))
                                    .foregroundStyle(AearTheme.coralInk(scheme))
                                    .fixedSize(horizontal: false, vertical: true)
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
                            if coordinator.hasActiveInsight {
                                insightContentView(insight, keyPrefix: "active", compactFocus: searching)
                            } else if !searching && coordinator.notice == nil {
                                if coordinator.hasPreparedCheatSheet {
                                    VStack(alignment: .leading, spacing: 8) {
                                        Button {
                                            isCheatSheetExpanded.toggle()
                                        } label: {
                                            HStack(spacing: 6) {
                                                Image(systemName: "bolt.fill")
                                                    .font(.system(size: 11, weight: .semibold))
                                                    .foregroundStyle(AearTheme.cerulean)
                                                Text("本场备战速查卡")
                                                    .font(.system(size: 13, weight: .semibold))
                                                    .foregroundStyle(.primary)
                                                Spacer()
                                                Image(systemName: isCheatSheetExpanded ? "chevron.up" : "chevron.down")
                                                    .font(.system(size: 10.5, weight: .semibold))
                                                    .foregroundStyle(AearTheme.secondaryInk(scheme))
                                            }
                                        }
                                        .buttonStyle(.plain)
                                        if isCheatSheetExpanded {
                                            MarkdownMessageView(text: coordinator.activeCheatSheetMarkdown, compact: true)
                                        }
                                    }
                                    .padding(12)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(
                                        scheme == .dark ? Color.white.opacity(0.06) : Color.white.opacity(0.75),
                                        in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    )
                                }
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
                            if !coordinator.insightHistory.isEmpty {
                                Divider().padding(.top, 2)
                                HStack(spacing: 5) {
                                    Image(systemName: "clock.arrow.circlepath")
                                        .font(.system(size: 11, weight: .semibold))
                                    Text("历史提词 · \(coordinator.insightHistory.count)")
                                        .font(.system(size: 12, weight: .semibold))
                                    Spacer()
                                    Button("清空", action: coordinator.clearInsightHistory)
                                        .buttonStyle(.plain)
                                        .font(.system(size: 11.5))
                                }
                                .foregroundStyle(AearTheme.secondaryInk(scheme))

                                ForEach(coordinator.insightHistory) { entry in
                                    VStack(alignment: .leading, spacing: 10) {
                                        insightContentView(
                                            entry.snapshot,
                                            keyPrefix: entry.id.uuidString,
                                            timestampMS: entry.timestampMS
                                        )
                                    }
                                    .frame(maxWidth: .infinity, alignment: .topLeading)
                                    .padding(12)
                                    .background(
                                        scheme == .dark ? Color.white.opacity(0.045) : Color.white.opacity(0.52),
                                        in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                                            .strokeBorder(
                                                scheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.06),
                                                lineWidth: 1
                                            )
                                    )
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                        .padding(.vertical, 14)
                    }
                    .onChange(of: insight.lastUpdatedMS) { _, _ in
                        if insight.isManualPrompt && !coordinator.hasActiveInsight {
                            withAnimation(.easeOut(duration: 0.16)) {
                                proxy.scrollTo("insight-top", anchor: .top)
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 18)
        }
    }

    @ViewBuilder
    private func insightContentView(
        _ item: CopilotInsightSnapshot,
        keyPrefix: String,
        timestampMS: Int64? = nil,
        compactFocus: Bool = false
    ) -> some View {
        // Reply-first visual hierarchy: show immediately speakable replies and evidence at the top.
        if !item.replies.isEmpty {
            repliesListView(item.replies, keyPrefix: keyPrefix)
        }
        evidenceCardView(item.evidence)
        if !item.focus.isEmpty || !item.subtext.isEmpty || timestampMS != nil {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 9) {
                    Text("对话焦点")
                        .font(.system(size: timestampMS == nil ? 13.5 : 12.5, weight: .semibold))
                        .foregroundStyle(AearTheme.secondaryInk(scheme))
                        .fixedSize()
                    if !item.focus.isEmpty {
                        Text(item.focus)
                            .font(.system(size: timestampMS == nil ? 15 : 14, weight: .medium))
                            .lineSpacing(3)
                            .lineLimit(compactFocus ? 1 : nil)
                            .help(item.focus)
                    }
                    if let timestampMS {
                        Spacer(minLength: 4)
                        Text(Self.historyClock.string(from: Date(timeIntervalSince1970: Double(timestampMS) / 1000)))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(AearTheme.secondaryInk(scheme).opacity(0.8))
                            .fixedSize()
                    }
                }
                if !item.subtext.isEmpty {
                    Text(item.subtext)
                        .font(.system(size: timestampMS == nil ? 14 : 13))
                        .foregroundStyle(AearTheme.secondaryInk(scheme))
                        .lineSpacing(3)
                        .lineLimit(compactFocus ? 1 : nil)
                }
            }
            .textSelection(.enabled)
        }
        if !item.interjectionCue.isEmpty {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Image(systemName: "clock")
                Text(item.interjectionCue)
            }
            .font(.system(size: timestampMS == nil ? 14 : 13, weight: .medium))
            .foregroundStyle(AearTheme.secondaryInk(scheme))
            .accessibilityLabel("插话时机，\(item.interjectionCue)")
        }
    }

    @ViewBuilder
    private func evidenceCardView(_ evidence: CopilotEvidenceCard?) -> some View {
        if let item = evidence {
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

    private func repliesListView(_ replies: [CopilotReplyOption], keyPrefix: String) -> some View {
        VStack(spacing: 9) {
            ForEach(Array(replies.prefix(2).enumerated()), id: \.offset) { index, reply in
                let hoverKey = "\(keyPrefix)-\(index)"
                let isHovered = hoveredReplyKey == hoverKey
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
                .onHover { hoveredReplyKey = $0 ? hoverKey : nil }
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

            HStack(spacing: 8) {
                if let remoteURL = source.remoteURL {
                    Button("打开原在线文档 ↗") { NSWorkspace.shared.open(remoteURL) }
                        .buttonStyle(.borderedProminent)
                        .tint(AearTheme.cerulean)
                        .controlSize(.small)
                }
                if let file = source.file {
                    Button("在 Finder 中显示") { NSWorkspace.shared.activateFileViewerSelecting([file]) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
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
private final class WeakAnchorView {
    weak var view: NSView?
}

private final class FlippedMenuAnchorNSView: NSView {
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
}

private struct HUDMenuAnchor: NSViewRepresentable {
    let box: WeakAnchorView

    func makeNSView(context: Context) -> NSView {
        let view = FlippedMenuAnchorNSView()
        box.view = view
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        box.view = nsView
    }
}

@MainActor
private final class HUDMenuAction: NSObject {
    private let handler: @MainActor () -> Void
    init(_ handler: @escaping @MainActor () -> Void) { self.handler = handler }
    @objc func invoke() { handler() }
}

private final class HUDResizeGripNSView: NSView {
    var onResizeFinished: ((NSSize) -> Void)?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let strokeColor = isDark
            ? NSColor.white.withAlphaComponent(0.28)
            : NSColor.black.withAlphaComponent(0.22)
        strokeColor.setStroke()

        let path = NSBezierPath()
        path.lineWidth = 1.25
        path.lineCapStyle = .round
        let inset: CGFloat = 2.5
        for offset: CGFloat in [0, 4, 8] {
            path.move(to: NSPoint(x: bounds.maxX - inset - offset, y: bounds.minY + inset))
            path.line(to: NSPoint(x: bounds.maxX - inset, y: bounds.minY + inset + offset))
        }
        path.stroke()
    }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        let startPoint = NSEvent.mouseLocation
        let startFrame = window.frame
        let minSize = window.minSize
        let maxSize = window.maxSize

        while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            let current = NSEvent.mouseLocation
            let dx = current.x - startPoint.x
            let dy = startPoint.y - current.y
            let width = min(max(startFrame.width + dx, minSize.width), maxSize.width)
            let height = min(max(startFrame.height + dy, minSize.height), maxSize.height)
            let updated = NSRect(
                x: startFrame.minX,
                y: startFrame.maxY - height,
                width: width,
                height: height
            )
            window.setFrame(updated, display: true)
            if next.type == .leftMouseUp {
                onResizeFinished?(window.frame.size)
                break
            }
        }
    }
}

private struct HUDResizeGrip: NSViewRepresentable {
    let onResizeFinished: (NSSize) -> Void

    func makeNSView(context: Context) -> HUDResizeGripNSView {
        let view = HUDResizeGripNSView()
        view.onResizeFinished = onResizeFinished
        return view
    }

    func updateNSView(_ nsView: HUDResizeGripNSView, context: Context) {
        nsView.onResizeFinished = onResizeFinished
    }
}
