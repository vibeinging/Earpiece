import AearCore
import AppKit
import SwiftUI

/// Streaming-safe Pure Tahoe Spatial Glass Markdown renderer shared by the Stealth Copilot HUD
/// (`compact: true`) and the built-in MainWindow Agent Chat (`compact: false`).
@MainActor
struct MarkdownMessageView: View {
    @Environment(\.colorScheme) private var scheme
    let text: String
    var compact: Bool = false

    private var bodyFontSize: CGFloat { compact ? 14 : 15 }
    private var blockSpacing: CGFloat { compact ? 7 : 10 }
    private var lineSpacing: CGFloat { compact ? 4 : 5 }

    var body: some View {
        let blocks = MarkdownBlockParser.parse(text)
        VStack(alignment: .leading, spacing: blockSpacing) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { idx, block in
                blockView(block, isFirst: idx == 0)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func blockView(_ block: MarkdownBlock, isFirst: Bool) -> some View {
        switch block {
        case .heading(let level, let title):
            inlineText(title, fontSize: headingSize(level), weight: .semibold)
                .foregroundStyle(.primary)
                .padding(.top, isFirst ? 0 : (compact ? 6 : 10))

        case .paragraph(let content):
            inlineText(content, fontSize: bodyFontSize)
                .foregroundStyle(.primary)
                .lineSpacing(lineSpacing)

        case .codeBlock(let language, let code, _):
            MarkdownCodeBlockView(language: language, code: code, compact: compact)

        case .listItem(let orderedIndex, let indentLevel, let checkbox, let content):
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                if let checked = checkbox {
                    Image(systemName: checked ? "checkmark.square.fill" : "square")
                        .font(.system(size: compact ? 12 : 13, weight: .medium))
                        .foregroundStyle(checked ? AearTheme.pineGreenInk(scheme) : AearTheme.secondaryInk(scheme))
                        .frame(width: 15, alignment: .center)
                } else if let number = orderedIndex {
                    Text("\(number).")
                        .font(.system(size: bodyFontSize - 0.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(AearTheme.secondaryInk(scheme))
                        .frame(minWidth: 16, alignment: .trailing)
                } else {
                    Text(indentLevel == 0 ? "•" : "◦")
                        .font(.system(size: indentLevel == 0 ? bodyFontSize : bodyFontSize - 1, weight: indentLevel == 0 ? .bold : .semibold))
                        .foregroundStyle(indentLevel == 0 ? AearTheme.ceruleanInk(scheme).opacity(0.85) : AearTheme.secondaryInk(scheme))
                        .frame(width: 12, alignment: .center)
                }

                inlineText(content, fontSize: bodyFontSize)
                    .foregroundStyle(.primary)
                    .lineSpacing(lineSpacing - 0.5)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.leading, CGFloat(indentLevel) * (compact ? 12 : 16))

        case .blockquote(let content):
            HStack(alignment: .top, spacing: 9) {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(AearTheme.cerulean.opacity(0.65))
                    .frame(width: 2.5)
                inlineText(content, fontSize: bodyFontSize - 0.5)
                    .foregroundStyle(AearTheme.secondaryInk(scheme))
                    .lineSpacing(lineSpacing - 0.5)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, 2)

        case .table(let headers, let rows):
            MarkdownTableView(headers: headers, rows: rows, compact: compact)

        case .thematicBreak:
            Rectangle()
                .fill(AearTheme.hairline(scheme))
                .frame(height: 1)
                .padding(.vertical, compact ? 2 : 4)
        }
    }

    private func headingSize(_ level: Int) -> CGFloat {
        if compact {
            switch level {
            case 1: return 16.5
            case 2: return 15.5
            default: return 14.5
            }
        }
        switch level {
        case 1: return 19.5
        case 2: return 17.5
        case 3: return 16
        default: return 15
        }
    }

    private func inlineText(_ raw: String, fontSize: CGFloat, weight: Font.Weight = .regular) -> some View {
        Text(attributedInline(raw, fontSize: fontSize, weight: weight))
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func attributedInline(_ raw: String, fontSize: CGFloat, weight: Font.Weight) -> AttributedString {
        let balanced = MarkdownBlockParser.balanceStreamingInline(raw)
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible
        )
        guard var attributed = try? AttributedString(markdown: balanced, options: options) else {
            var fallback = AttributedString(raw)
            fallback.font = .system(size: fontSize, weight: weight)
            return fallback
        }

        attributed.font = .system(size: fontSize, weight: weight)
        for run in attributed.runs {
            let range = run.range
            if let intent = run.inlinePresentationIntent {
                if intent.contains(.code) {
                    attributed[range].font = .system(size: max(11.5, fontSize - 1.5), design: .monospaced)
                    attributed[range].foregroundColor = AearTheme.ceruleanInk(scheme)
                    attributed[range].backgroundColor = scheme == .dark
                        ? Color.white.opacity(0.09)
                        : AearTheme.ceruleanTintFill(scheme).opacity(0.75)
                } else if intent.contains(.stronglyEmphasized) && intent.contains(.emphasized) {
                    attributed[range].font = .system(size: fontSize, weight: .semibold).italic()
                } else if intent.contains(.stronglyEmphasized) {
                    attributed[range].font = .system(size: fontSize, weight: .semibold)
                } else if intent.contains(.emphasized) {
                    attributed[range].font = .system(size: fontSize, weight: weight).italic()
                }
            }
            if run.link != nil {
                attributed[range].foregroundColor = AearTheme.ceruleanInk(scheme)
                attributed[range].underlineStyle = .single
            }
        }
        return attributed
    }
}

@MainActor
private struct MarkdownCodeBlockView: View {
    @Environment(\.colorScheme) private var scheme
    let language: String
    let code: String
    let compact: Bool
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(language.isEmpty ? "代码" : language)
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(AearTheme.secondaryInk(scheme))
                Spacer()
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(code, forType: .string)
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                } label: {
                    HStack(spacing: 3.5) {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 10, weight: .medium))
                        Text(copied ? "已复制" : "复制")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(copied ? AearTheme.pineGreenInk(scheme) : AearTheme.secondaryInk(scheme))
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(scheme == .dark ? Color.white.opacity(0.04) : Color.black.opacity(0.025))

            Rectangle()
                .fill(AearTheme.hairline(scheme))
                .frame(height: 1)

            ScrollView(.horizontal, showsIndicators: false) {
                Text(code)
                    .font(.system(size: compact ? 12 : 12.5, design: .monospaced))
                    .foregroundStyle(.primary)
                    .lineSpacing(3.5)
                    .textSelection(.enabled)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 9)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(
            scheme == .dark ? Color.white.opacity(0.055) : AearTheme.subtleFill(scheme),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(AearTheme.hairline(scheme), lineWidth: 1)
        )
    }
}

@MainActor
private struct MarkdownTableView: View {
    @Environment(\.colorScheme) private var scheme
    let headers: [String]
    let rows: [[String]]
    let compact: Bool

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 0) {
                    ForEach(Array(headers.enumerated()), id: \.offset) { _, header in
                        Text(header)
                            .font(.system(size: compact ? 12 : 13, weight: .semibold))
                            .foregroundStyle(.primary)
                            .frame(minWidth: compact ? 84 : 112, alignment: .leading)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                    }
                }
                .background(scheme == .dark ? Color.white.opacity(0.06) : AearTheme.subtleFill(scheme))

                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    Rectangle()
                        .fill(AearTheme.hairline(scheme))
                        .frame(height: 1)
                    HStack(alignment: .top, spacing: 0) {
                        ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                            Text(cell)
                                .font(.system(size: compact ? 12 : 13))
                                .foregroundStyle(.primary)
                                .frame(minWidth: compact ? 84 : 112, alignment: .leading)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6.5)
                                .textSelection(.enabled)
                        }
                    }
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(AearTheme.hairline(scheme), lineWidth: 1)
        )
    }
}

// MARK: - Shared Agent Tool Trace & Citations

/// Compact collapsible tool execution trace for the Mini-Pi Agent Loop, shared across
/// the Stealth Copilot HUD and MainWindow built-in Agent Chat.
@MainActor
struct AgentToolTraceView: View {
    @Environment(\.colorScheme) private var scheme
    let steps: [CopilotToolStep]
    let isStreaming: Bool
    var compact: Bool = true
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
                            .font(.system(size: compact ? 12 : 12.5, weight: .medium))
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
                            .font(.system(size: compact ? 11.5 : 12, weight: .semibold))
                            .foregroundStyle(errorCount > 0 ? AearTheme.coralInk(scheme) : AearTheme.pineGreenInk(scheme))
                        Text(isStreaming ? "已查证 \(steps.count) 步，正在组织回答…" : "已自主查证 \(steps.count) 步")
                            .font(.system(size: compact ? 12 : 12.5, weight: .medium))
                            .foregroundStyle(AearTheme.secondaryInk(scheme))
                    }
                    Spacer(minLength: 4)
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(AearTheme.secondaryInk(scheme))
                }
                .padding(.horizontal, compact ? 10 : 12)
                .padding(.vertical, compact ? 5.5 : 6.5)
                .background(
                    scheme == .dark ? Color.white.opacity(0.07) : (compact ? Color.white.opacity(0.72) : AearTheme.subtleFill(scheme)),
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
                .padding(.horizontal, compact ? 10 : 12)
                .padding(.vertical, 8)
                .background(
                    scheme == .dark ? Color.white.opacity(0.045) : (compact ? Color.white.opacity(0.55) : AearTheme.subtleFill(scheme).opacity(0.75)),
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
        case "read_live_transcript": return "waveform"
        case "search_by_speaker": return "person.wave.2"
        case "manage_todos": return "checklist"
        case "manage_notes": return "square.and.pencil"
        case "update_meeting_summary": return "doc.badge.gearshape"
        case "calendar": return "calendar"
        case "schedule_reminder": return "bell.badge"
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

/// Shared clickable citation pill bar for code files and historical meetings.
@MainActor
struct ChatCitationsRow: View {
    @Environment(\.colorScheme) private var scheme
    let items: [String]
    var onOpen: (String) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    Button {
                        onOpen(item)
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
                            scheme == .dark ? Color.white.opacity(0.08) : AearTheme.subtleFill(scheme),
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
}

/// Shared workspace profile editor used by both the Stealth HUD and MainWindow built-in Agent Chat.
@MainActor
struct WorkspaceProfileEditorView: View {
    @Environment(\.colorScheme) private var scheme
    @ObservedObject var coordinator: CopilotCoordinator
    @State var profile: CopilotWorkspaceProfile
    var stealthOpenPanel: Bool = false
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
        if stealthOpenPanel {
            NSApp.activate(ignoringOtherApps: true)
            picker.sharingType = .none
            picker.level = NSWindow.Level(rawValue: max(NSWindow.Level.modalPanel.rawValue, NSWindow.Level.floating.rawValue + 1))
        }
        guard picker.runModal() == .OK else { return }
        for url in picker.urls where !profile.folderPaths.contains(url.path) {
            profile.folderPaths.append(url.path)
        }
    }
}
