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

private struct HUDGlass: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.glassEffect(.regular, in: .rect(cornerRadius: 23))
        } else {
            content.background(.thickMaterial, in: RoundedRectangle(cornerRadius: 23))
        }
    }
}

@MainActor
struct CopilotHUD: View {
    @ObservedObject var coordinator: CopilotCoordinator
    @State private var editing: CopilotWorkspaceProfile?
    @State private var copied: String?
    private var insight: CopilotInsightSnapshot { coordinator.insight }

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 9) {
                Image(systemName: "waveform").foregroundStyle(.mint)
                Text("耳返").font(.headline)
                if coordinator.isHUDCollapsed {
                    Text(insight.isStreaming ? "思考中…" : "⌥⌘E").foregroundStyle(.secondary)
                } else {
                    Text("🔒 防投屏隐形中").font(.caption.bold())
                    Text("全屏共享仍可能可见").font(.caption2).foregroundStyle(.orange)
                }
                Spacer()
                Button(action: coordinator.toggleCollapse) {
                    Image(systemName: coordinator.isHUDCollapsed ? "arrow.up.left.and.arrow.down.right" : "minus")
                }.help(coordinator.isHUDCollapsed ? "展开" : "收起")
                Button(action: coordinator.hideHUD) { Image(systemName: "xmark") }.help("隐藏耳返 ⌥⌘E")
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 5)

            if !coordinator.isHUDCollapsed {
                if let source = coordinator.sourcePreview {
                    VStack(alignment: .leading, spacing: 12) {
                        Button("‹ 返回副驾", action: coordinator.dismissSource)
                        Text(source.title).font(.headline)
                        ScrollView {
                            Text(source.text)
                                .font(source.file == nil ? .body : .system(.body, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        if let file = source.file {
                            Button("在 Finder 中显示") { NSWorkspace.shared.activateFileViewerSelecting([file]) }
                        }
                    }
                } else if let editing {
                    WorkspaceForm(coordinator: coordinator, profile: editing) { self.editing = nil }
                } else {
                    toolbar
                    if let notice = coordinator.notice {
                        Text(notice).font(.caption).foregroundStyle(.orange)
                    }
                    ScrollView {
                        VStack(spacing: 9) {
                            captions
                            card("🎯  焦点与潜台词", tint: .cyan) {
                                Text(insight.focus.isEmpty ? "等待对方发言…" : insight.focus).font(.headline)
                                if !insight.subtext.isEmpty { Text(insight.subtext).foregroundStyle(.secondary) }
                            }
                            replies
                            evidence
                        }
                    }
                    .scrollIndicators(.hidden)
                }
            }
        }
        .padding(coordinator.isHUDCollapsed ? 10 : 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(LinearGradient(colors: [.teal.opacity(0.13), .indigo.opacity(0.11)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing),
                    in: RoundedRectangle(cornerRadius: 23))
        .modifier(HUDGlass())
        .tint(.mint)
        .preferredColorScheme(.dark)
    }

    private var toolbar: some View {
        VStack(spacing: 8) {
            HStack {
                Menu {
                    Button("不绑定工作区") { coordinator.selectWorkspaceProfile(nil) }
                    ForEach(coordinator.workspaceProfiles) { profile in
                        Button(profile.name) { coordinator.selectWorkspaceProfile(profile.id) }
                    }
                } label: {
                    Label(coordinator.activeProfile?.name ?? "选择工作区", systemImage: "folder")
                        .lineLimit(1)
                }
                if let profile = coordinator.activeProfile {
                    Button { editing = profile } label: { Image(systemName: "pencil") }.help("编辑工作区和本场目标")
                }
                Button { editing = CopilotWorkspaceProfile(name: "") } label: { Image(systemName: "plus") }
                    .help("新建工作区")
                if coordinator.isIndexingWorkspace {
                    ProgressView().controlSize(.small)
                } else if let brief = coordinator.activeBrief {
                    Text("\(brief.indexedFileCount) 文件 · \(brief.buildElapsedMS) ms")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            if !coordinator.sessionGoal.isEmpty {
                Text(coordinator.sessionGoal).lineLimit(2).font(.caption).foregroundStyle(.mint)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Text("对方").font(.caption.bold()).foregroundStyle(.secondary)
                Picker("对方语言", selection: Binding(get: { coordinator.peerLanguageMode },
                                                   set: { coordinator.setPeerLanguageMode($0) })) {
                    Text("中文").tag(PeerLanguageMode.chinese)
                    Text("EN 同传").tag(PeerLanguageMode.english)
                    Text("双语").tag(PeerLanguageMode.bilingualAuto)
                }.labelsHidden().pickerStyle(.segmented)
            }
        }
    }

    private func card<Content: View>(_ title: String, tint: Color, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.caption.bold()).foregroundStyle(tint)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.black.opacity(0.19), in: RoundedRectangle(cornerRadius: 15))
        .overlay(RoundedRectangle(cornerRadius: 15).stroke(tint.opacity(0.18)))
    }

    private var captions: some View {
        card("实时字幕", tint: .mint) {
            if coordinator.liveTurns.isEmpty {
                Text("录音开始后，这里会显示双方的发言").foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(coordinator.liveTurns) { turn in
                            HStack(alignment: .firstTextBaseline) {
                                Text(turn.role == .me ? "[我]" : turn.role == .peer ? "[对方]" : "[现场]")
                                    .font(.caption.bold()).foregroundStyle(turn.role == .me ? Color.mint : .cyan)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(turn.text).opacity(turn.isFinal ? 1 : 0.75)
                                    if let translation = turn.translatedText {
                                        Text(translation).foregroundStyle(.mint)
                                    }
                                }
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                .defaultScrollAnchor(.bottom)
                .frame(height: 115)
                .textSelection(.enabled)
            }
        }
    }

    private var replies: some View {
        card("💬  可以这样说", tint: .mint) {
            ForEach(Array(insight.replies.enumerated()), id: \.offset) { _, reply in
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(reply.stance).font(.caption.bold()).foregroundStyle(.mint)
                        Text(reply.primaryText).textSelection(.enabled)
                        if let hint = reply.chineseHint { Text(hint).foregroundStyle(.secondary) }
                    }
                    Spacer()
                    Button {
                        NSPasteboard.general.clearContents()
                        if NSPasteboard.general.setString(reply.primaryText, forType: .string) { copied = reply.primaryText }
                    } label: {
                        Image(systemName: copied == reply.primaryText ? "checkmark" : "doc.on.doc")
                    }.help("复制回复原文")
                }
                Divider()
            }
            HStack {
                if !insight.interjectionCue.isEmpty {
                    Text("⚡ " + insight.interjectionCue).foregroundStyle(.yellow)
                }
                Spacer()
                if insight.isStreaming { ProgressView().controlSize(.small) }
                Button("💡 帮我接话", action: coordinator.triggerManualAssist)
                    .buttonStyle(.borderedProminent).foregroundStyle(.black)
            }
        }
    }

    private var evidence: some View {
        card("🔍  查证", tint: .orange) {
            HStack {
                TextField("查代码、方案或历史会议", text: $coordinator.quickLookupQuery)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { coordinator.submitLookupQuery(coordinator.quickLookupQuery) }
                Button { coordinator.submitLookupQuery(coordinator.quickLookupQuery) } label: {
                    Image(systemName: "arrow.up.circle.fill").font(.title2)
                }.buttonStyle(.plain).help("查询")
            }
            if let evidence = insight.evidence {
                if evidence.isFactMismatchWarning {
                    Text("⚠️ 事实出入，请核对原文").bold().foregroundStyle(.orange)
                }
                Text(evidence.conclusion).textSelection(.enabled)
                ForEach(Array(evidence.citations.enumerated()), id: \.offset) { _, citation in
                    Button { coordinator.openCitation(citation, query: evidence.query) } label: {
                        Label(citation, systemImage: "arrow.up.right").font(.caption).lineLimit(2)
                    }.buttonStyle(.link)
                }
            }
        }
    }
}

@MainActor
private struct WorkspaceForm: View {
    @ObservedObject var coordinator: CopilotCoordinator
    @State var profile: CopilotWorkspaceProfile
    let close: () -> Void
    @State private var meetings: [ConversationSummaryRecord] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("会前备战").font(.title3.bold())
            TextField("工作区名称", text: $profile.name)
            TextField("本场目标或底牌", text: $profile.sessionGoal, axis: .vertical).lineLimit(2...4)
            Button("添加项目文件夹…", action: chooseFolders)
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
                    Text("置顶近期会议").bold()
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
                    .disabled(profile.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if let notice = coordinator.notice { Text(notice).foregroundStyle(.orange) }
        }
        .textFieldStyle(.roundedBorder)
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
