import AearCore
import AppKit
import SwiftUI

/// Native Pure Tahoe Spatial Glass built-in Mini-Pi Agent Chat inside MainWindow (`问 AI`).
/// Shares live conversation state, workspace context, and unbounded tool loop with the Stealth HUD.
@MainActor
struct AppAgentChatView: View {
    @Environment(\.colorScheme) private var scheme
    @ObservedObject var recorder: RecorderController
    @ObservedObject var transcript: TranscriptController
    @ObservedObject var copilot: CopilotCoordinator
    let openSettings: () -> Void
    let onJumpToMeeting: (_ day: String, _ startMS: Int64) -> Void

    @FocusState private var composerFocused: Bool
    @State private var editingProfile: CopilotWorkspaceProfile?
    @State private var recentMeetings: [ConversationSummaryRecord] = []
    @State private var copiedText: String?
    @State private var copyResetTask: Task<Void, Never>?

    private var hasConfiguredLLM: Bool {
        recorder.settings.llm.enabled
    }

    var body: some View {
        VStack(spacing: 0) {
            topContextBar
                .padding(.horizontal, 34)
                .padding(.top, 22)
                .padding(.bottom, 12)

            Rectangle()
                .fill(AearTheme.hairline(scheme))
                .frame(height: 1)

            if !hasConfiguredLLM {
                llmSetupBanner
                    .padding(.horizontal, 34)
                    .padding(.top, 14)
            }

            if let notice = copilot.appChatNotice {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.circle")
                        .font(.system(size: 13))
                    Text(notice)
                        .font(.system(size: 13))
                    Spacer()
                }
                .foregroundStyle(AearTheme.coralInk(scheme))
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(AearTheme.coralTintFill(scheme), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .frame(maxWidth: 820)
                .padding(.horizontal, 34)
                .padding(.top, 12)
            }

            if copilot.appChatMessages.isEmpty {
                emptyCanvas
            } else {
                messagesCanvas
            }

            composerBar
                .frame(maxWidth: 820)
                .padding(.horizontal, 34)
                .padding(.top, 8)
                .padding(.bottom, 22)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AearTheme.canvasBackground(scheme))
        .task {
            recentMeetings = await copilot.recentMeetings()
        }
        .onDisappear {
            copyResetTask?.cancel()
        }
        .sheet(item: $editingProfile) { profile in
            WorkspaceProfileEditorView(coordinator: copilot, profile: profile, stealthOpenPanel: false) {
                editingProfile = nil
            }
            .padding(22)
            .frame(width: 460, height: 500)
        }
        .sheet(isPresented: Binding(
            get: { copilot.appChatSourcePreview != nil },
            set: { if !$0 { copilot.dismissAppChatSource() } }
        )) {
            if let source = copilot.appChatSourcePreview {
                citationPreviewSheet(source)
            }
        }
    }

    // MARK: - Top Minimal Context Bar

    private var topContextBar: some View {
        let profile = copilot.activeProfile
        let fileCount = copilot.activeBrief.map { " · \($0.indexedFileCount) 文件" } ?? ""
        return HStack(spacing: 10) {
            // Workspace profile menu
            Menu {
                Button("不绑定项目工作区") { copilot.selectWorkspaceProfile(nil) }
                if !copilot.workspaceProfiles.isEmpty {
                    Divider()
                    ForEach(copilot.workspaceProfiles) { item in
                        Button {
                            copilot.selectWorkspaceProfile(item.id)
                        } label: {
                            if item.id == copilot.activeProfileID {
                                Label(item.name, systemImage: "checkmark")
                            } else {
                                Text(item.name)
                            }
                        }
                    }
                }
                Divider()
                if let profile {
                    Button("编辑「\(profile.name)」…") { editingProfile = profile }
                }
                Button("新建备战工作区…") { editingProfile = CopilotWorkspaceProfile(name: "") }
            } label: {
                HStack(spacing: 5.5) {
                    Image(systemName: "folder")
                        .font(.system(size: 12, weight: .medium))
                    Text((profile?.name ?? "挂载项目工作区") + fileCount)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9.5, weight: .semibold))
                        .opacity(0.65)
                }
                .foregroundStyle(profile != nil ? AearTheme.ceruleanInk(scheme) : AearTheme.secondaryInk(scheme))
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .background(
                    profile != nil ? AearTheme.ceruleanTintFill(scheme) : AearTheme.subtleFill(scheme),
                    in: Capsule()
                )
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("挂载本地代码/文档文件夹后，AI 可自主执行 ls / find / grep / read / git 查证")

            if copilot.isIndexingWorkspace {
                ProgressView().controlSize(.mini)
            }

            // Focused meeting chip or picker
            if let focused = copilot.focusedMeeting {
                HStack(spacing: 5) {
                    Image(systemName: "waveform")
                        .font(.system(size: 11, weight: .semibold))
                    Text("\(TranscriptController.shortDayLabel(for: focused.day)) · \(focused.title)")
                        .font(.system(size: 12.5, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Button {
                        copilot.setFocusedMeeting(nil)
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12))
                            .opacity(0.75)
                    }
                    .buttonStyle(.plain)
                    .help("取消关联此场会议")
                }
                .foregroundStyle(AearTheme.pineGreenInk(scheme))
                .padding(.horizontal, 11)
                .padding(.vertical, 5.5)
                .background(AearTheme.pineGreenTintFill(scheme), in: Capsule())
                .frame(maxWidth: 280, alignment: .leading)
            } else {
                Menu {
                    let todayItems = transcript.conversationItems.filter { !$0.isNoiseSnippet }
                    if !todayItems.isEmpty {
                        Section("当前日期记录") {
                            ForEach(todayItems.prefix(8)) { meta in
                                Button {
                                    let day = meta.conversation.segments.first?.day ?? transcript.day
                                    copilot.setFocusedMeeting(.init(
                                        day: day,
                                        conversationStartMS: meta.conversation.startMS,
                                        title: meta.displayTitle,
                                        summary: meta.summary?.summary ?? ""
                                    ))
                                } label: {
                                    Text("\(String(DayTime.clockString(forMS: meta.conversation.startMS).prefix(5))) · \(meta.displayTitle)")
                                }
                            }
                        }
                    }
                    if !recentMeetings.isEmpty {
                        Section("近期会议纪要") {
                            ForEach(recentMeetings.prefix(10)) { m in
                                Button {
                                    copilot.setFocusedMeeting(.init(
                                        day: m.day,
                                        conversationStartMS: m.conversationStartMS,
                                        title: m.title,
                                        summary: m.summary
                                    ))
                                } label: {
                                    Text("\(TranscriptController.shortDayLabel(for: m.day)) · \(m.title)")
                                }
                            }
                        }
                    }
                    if todayItems.isEmpty && recentMeetings.isEmpty {
                        Text("暂无可关联的会议记录")
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "waveform")
                            .font(.system(size: 11.5, weight: .medium))
                        Text("关联会议")
                            .font(.system(size: 12.5, weight: .medium))
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9.5, weight: .semibold))
                            .opacity(0.65)
                    }
                    .foregroundStyle(AearTheme.secondaryInk(scheme))
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                    .background(AearTheme.subtleFill(scheme), in: Capsule())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("指定某场会议作为重点上下文（不选时 AI 也可自动跨全库检索历史会议）")
            }

            Spacer(minLength: 8)

            if !copilot.appChatMessages.isEmpty {
                Button {
                    copilot.clearAppChat()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "trash")
                            .font(.system(size: 11.5))
                        Text("清空")
                            .font(.system(size: 12.5, weight: .medium))
                    }
                    .foregroundStyle(AearTheme.secondaryInk(scheme))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5.5)
                    .background(AearTheme.subtleFill(scheme), in: Capsule())
                }
                .buttonStyle(.plain)
                .help("清空当前对话并重置多轮上下文")
            }

            Button {
                copilot.toggleHUD()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "rectangle.on.rectangle")
                        .font(.system(size: 11.5, weight: .medium))
                    Text(copilot.isHUDVisible ? "隐藏悬浮窗" : "防投屏悬浮窗")
                        .font(.system(size: 12.5, weight: .medium))
                }
                .foregroundStyle(copilot.isHUDVisible ? AearTheme.ceruleanInk(scheme) : AearTheme.secondaryInk(scheme))
                .padding(.horizontal, 11)
                .padding(.vertical, 5.5)
                .background(
                    copilot.isHUDVisible ? AearTheme.ceruleanTintFill(scheme) : AearTheme.subtleFill(scheme),
                    in: Capsule()
                )
            }
            .buttonStyle(.plain)
            .help("切换置顶防投屏悬浮窗（⌥⌘E），对话记录实时同步")
        }
    }

    // MARK: - LLM Setup Banner

    private var llmSetupBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: "sparkles")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(AearTheme.cerulean)
            VStack(alignment: .leading, spacing: 2) {
                Text("尚未开启 AI 大模型")
                    .font(.system(size: 13.5, weight: .semibold))
                Text("配置 DeepSeek、通义千问、OpenAI 或本机 Ollama 后，即可在这里与防投屏浮窗里多步查证会议与代码。")
                    .font(.system(size: 12.5))
                    .foregroundStyle(AearTheme.secondaryInk(scheme))
            }
            Spacer()
            Button("去配置 →", action: openSettings)
                .buttonStyle(.borderedProminent)
                .tint(AearTheme.cerulean)
                .controlSize(.small)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(AearTheme.ceruleanTintFill(scheme).opacity(0.65), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .frame(maxWidth: 820)
    }

    // MARK: - Empty State

    private var starterPrompts: [(icon: String, title: String, query: String)] {
        if let focused = copilot.focusedMeeting {
            return [
                ("list.bullet.rectangle", "提炼核心结论与分歧", "帮我精读《\(focused.title)》的完整原话，提炼核心结论、未决分歧和各方立场。"),
                ("checkmark.circle", "核对承诺的待办与负责人", "在这场《\(focused.title)》里，谁承诺了哪些具体事项和截止时间？请逐条核对原话。"),
                ("chevron.left.forwardslash.chevron.right", "结合项目代码查证细节", "结合当前工作区代码，核实《\(focused.title)》里提到的技术实现或参数有没有出入。"),
                ("clock.arrow.circlepath", "对比历史相关会议", "检索之前相关的历史会议，看看这次《\(focused.title)》的结论和之前有没有变化。"),
            ]
        }
        return [
            ("waveform.badge.magnifyingglass", "跨历史会议查决议", "帮我检索最近的会议记录，总结一下最近几次会议敲定的重点事项和待办。"),
            ("chevron.left.forwardslash.chevron.right", "结合代码核对方案逻辑", "帮我查一下当前项目工作区的核心架构，并结合最近会议讨论梳理需要注意的逻辑。"),
            ("arrow.triangle.branch", "查最近 Git 改动记录", "帮我看看工作区最近的 git log 和变更，概括近期主要改动了什么。"),
            ("text.bubble", "整理刚才的发言与回复", "刚才会议里对方提到的重点是什么？帮我理清脉络并拟一段简洁得体的回复。"),
        ]
    }

    private var emptyCanvas: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 22, weight: .semibold))
                            .foregroundStyle(AearTheme.cerulean)
                        Text("问耳返 AI")
                            .font(AearFont.heroTitle)
                            .foregroundStyle(.primary)
                    }
                    Text("由 Mini-Pi Agent 驱动，支持无步数上限自主查本地项目代码、Git 记录、全库历史会议，并可直接生成与管理耳返待办。")
                        .font(.system(size: 14.5))
                        .foregroundStyle(AearTheme.secondaryInk(scheme))
                        .lineSpacing(3.5)
                }

                LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
                    ForEach(starterPrompts, id: \.title) { item in
                        Button {
                            copilot.sendAppChatMessage(item.query)
                        } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 6) {
                                    Image(systemName: item.icon)
                                        .font(.system(size: 12.5, weight: .semibold))
                                        .foregroundStyle(AearTheme.ceruleanInk(scheme))
                                    Text(item.title)
                                        .font(.system(size: 14, weight: .semibold))
                                        .foregroundStyle(.primary)
                                    Spacer()
                                    Image(systemName: "arrow.up.right")
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(AearTheme.secondaryInk(scheme).opacity(0.6))
                                }
                                Text(item.query)
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(AearTheme.secondaryInk(scheme))
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(AearTheme.subtleFill(scheme), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 13, style: .continuous)
                                    .strokeBorder(AearTheme.hairline(scheme), lineWidth: 1)
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(maxWidth: 820, alignment: .leading)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 34)
            .padding(.top, 56)
            .padding(.bottom, 28)
        }
    }

    // MARK: - Messages Stream

    private var messagesCanvas: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 22) {
                    ForEach(copilot.appChatMessages) { message in
                        messageRow(message)
                    }
                    Color.clear.frame(height: 1).id("app-chat-bottom")
                }
                .frame(maxWidth: 820, alignment: .leading)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 34)
                .padding(.vertical, 24)
            }
            .onChange(of: copilot.appChatMessages.last, initial: true) { _, _ in
                proxy.scrollTo("app-chat-bottom", anchor: .bottom)
            }
        }
    }

    @ViewBuilder
    private func messageRow(_ message: CopilotChatMessage) -> some View {
        if message.role == .user {
            HStack {
                Spacer(minLength: 96)
                Text(message.text)
                    .font(.system(size: 15))
                    .foregroundStyle(.primary)
                    .lineSpacing(4)
                    .textSelection(.enabled)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 11)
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
            VStack(alignment: .leading, spacing: 10) {
                if !message.toolSteps.isEmpty {
                    AgentToolTraceView(steps: message.toolSteps, isStreaming: message.isStreaming, compact: false)
                }

                if message.text.isEmpty && message.isStreaming {
                    if message.toolSteps.isEmpty {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("正在结合会议与工作区资料思考…")
                                .font(.system(size: 14))
                                .foregroundStyle(AearTheme.secondaryInk(scheme))
                        }
                    }
                } else {
                    MarkdownMessageView(text: message.text, compact: false)
                }

                HStack(spacing: 8) {
                    if !message.citations.isEmpty {
                        ChatCitationsRow(items: message.citations) { citation in
                            copilot.openAppChatCitation(citation, query: message.retrievalQuery)
                        }
                    }
                    if message.isStreaming && !message.text.isEmpty {
                        ProgressView().controlSize(.mini)
                    }
                    Spacer(minLength: 8)
                    if !message.text.isEmpty {
                        Button {
                            copyMessage(message.text)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: copiedText == message.text ? "checkmark" : "doc.on.doc")
                                    .font(.system(size: 11.5, weight: .medium))
                                Text(copiedText == message.text ? "已复制" : "复制")
                                    .font(.system(size: 12, weight: .medium))
                            }
                            .foregroundStyle(copiedText == message.text ? AearTheme.pineGreenInk(scheme) : AearTheme.secondaryInk(scheme))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(AearTheme.subtleFill(scheme), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .help("复制完整 Markdown 回答")
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - Docked Pill Composer

    private var composerBar: some View {
        let canSend = !copilot.appChatInputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return HStack(alignment: .bottom, spacing: 10) {
            Image(systemName: "sparkles")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(AearTheme.secondaryInk(scheme))
                .padding(.bottom, 8)

            TextField("问 AI，查会议原话、历史决议或项目代码…（⏎ 发送，⇧⏎ 换行）", text: $copilot.appChatInputText, axis: .vertical)
                .textFieldStyle(.plain)
                .focusEffectDisabled()
                .font(.system(size: 14.5))
                .lineLimit(1...5)
                .focused($composerFocused)
                .padding(.vertical, 7)
                .onKeyPress(keys: [.return]) { press in
                    if press.modifiers.contains(.shift) {
                        return .ignored
                    }
                    guard !copilot.appChatInputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        return .handled
                    }
                    copilot.sendAppChatMessage()
                    return .handled
                }

            if copilot.isAppChatStreaming {
                Button {
                    copilot.stopAppChat()
                } label: {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 32, height: 32)
                        .background(AearTheme.coralAmber, in: Circle())
                }
                .buttonStyle(.plain)
                .help("停止当前查证与生成")
            } else {
                Button {
                    copilot.sendAppChatMessage()
                } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 13.5, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 32, height: 32)
                        .background(canSend ? AearTheme.cerulean : AearTheme.cerulean.opacity(0.36), in: Circle())
                }
                .buttonStyle(.plain)
                .disabled(!canSend)
                .help("发送给耳返 AI")
            }
        }
        .padding(.leading, 16)
        .padding(.trailing, 7)
        .padding(.vertical, 5)
        .background(
            scheme == .dark ? Color.white.opacity(0.07) : Color.white,
            in: RoundedRectangle(cornerRadius: 22, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(
                    composerFocused ? AearTheme.cerulean.opacity(0.6) : AearTheme.hairline(scheme),
                    lineWidth: composerFocused ? 1.5 : 1
                )
        )
        .shadow(
            color: Color.black.opacity(scheme == .dark ? 0.22 : 0.05),
            radius: 10, x: 0, y: 3
        )
    }

    // MARK: - Citation Preview Sheet

    private func citationPreviewSheet(_ source: CopilotCoordinator.SourcePreview) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(source.title)
                    .font(AearFont.sectionTitle)
                    .lineLimit(2)
                Spacer()
                Button("关闭") { copilot.dismissAppChatSource() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }

            Divider()

            ScrollView {
                Text(source.text)
                    .font(source.file == nil ? AearFont.body : AearFont.mono)
                    .lineSpacing(4.5)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            HStack(spacing: 10) {
                if let file = source.file {
                    Button("在 Finder 中显示") {
                        NSWorkspace.shared.activateFileViewerSelecting([file])
                    }
                    .buttonStyle(.bordered)
                }
                if let meeting = copilot.appChatPreviewedMeetingHit {
                    Button("跳转到该场会议记录 →") {
                        copilot.dismissAppChatSource()
                        onJumpToMeeting(meeting.day, meeting.conversationStartMS)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(AearTheme.cerulean)
                }
                Spacer()
            }
        }
        .padding(22)
        .frame(width: 560, height: 420)
    }

    private func copyMessage(_ text: String) {
        NSPasteboard.general.clearContents()
        guard NSPasteboard.general.setString(text, forType: .string) else { return }
        copiedText = text
        copyResetTask?.cancel()
        copyResetTask = Task {
            do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
            copiedText = nil
        }
    }
}
