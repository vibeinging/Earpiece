import AearCore
import AppKit
import SwiftUI

/// Pure Tahoe Spatial Glass borderless Todo List canvas (`todos()` in `dir-3.html`).
/// Zero card-in-card borders: pure porcelain document rows divided by 1px hairlines.
struct TodoListView: View {
    @Environment(\.colorScheme) private var scheme
    let transcript: TranscriptController
    @ObservedObject var todoState: TodoUIState
    var onOpenRecords: () -> Void = {}

    private enum Filter: String, CaseIterable, Hashable {
        case open = "未完成"
        case all = "全部"
        case done = "已完成"
    }

    @State private var filter: Filter = .open
    @State private var newTaskText = ""
    @State private var copiedNotice = false
    @State private var expandedSummaryID: String?

    private var filteredTodos: [TodoEntry] {
        switch filter {
        case .open: return todoState.openTodos
        case .all: return todoState.todos
        case .done: return todoState.doneTodos
        }
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    headerBar
                    if let error = todoState.writeError {
                        Text(error).font(AearFont.meta).foregroundStyle(.red)
                    }

                    // Filter segmented control + borderless quick-add input
                    HStack(spacing: 14) {
                        TahoeSegmentedControl(
                            options: Filter.allCases.map { .init(value: $0, title: $0.rawValue) },
                            selection: $filter,
                            equalWidth: false
                        )

                        quickAddBar
                    }
                    .padding(.top, 16)

                    Rectangle()
                        .fill(AearTheme.hairline(scheme))
                        .frame(height: 1)
                        .padding(.top, 18)

                    if filteredTodos.isEmpty {
                        emptyState
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 64)
                    } else {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(filteredTodos.enumerated()), id: \.element.id) { index, item in
                                TodoListRowView(
                                    item: item,
                                    transcript: transcript,
                                    isExpanded: expandedSummaryID == item.id,
                                    onToggleSummary: {
                                        withAnimation(.easeInOut(duration: 0.16)) {
                                            expandedSummaryID = (expandedSummaryID == item.id) ? nil : item.id
                                        }
                                    },
                                    onJumpToConversation: { summary in
                                        transcript.jumpToConversation(day: summary.day, conversationStartMS: summary.conversationStartMS)
                                        onOpenRecords()
                                    },
                                    onJumpToMeeting: { day, startMS in
                                        transcript.jumpToConversation(day: day, conversationStartMS: startMS)
                                        onOpenRecords()
                                    }
                                )
                                if index < filteredTodos.count - 1 {
                                    Rectangle()
                                        .fill(AearTheme.hairline(scheme))
                                        .frame(height: 1)
                                }
                            }
                        }
                    }
                }
                .frame(maxWidth: 880, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 38)
                .padding(.top, 26)
                .padding(.bottom, transcript.player.segment != nil ? 96 : 36)
            }

            PlaybackCapsule(player: transcript.player)
                .padding(.bottom, 18)
                .animation(.spring(response: 0.3, dampingFraction: 0.85), value: transcript.player.segment != nil)
        }
    }

    private var headerBar: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 9) {
                    Text("待办清单")
                        .font(AearFont.heroTitle)
                    if todoState.openCount > 0 {
                        TahoeTagPill(text: "\(todoState.openCount) 条未完成", style: .blue)
                    } else {
                        TahoeTagPill(text: "已全部清空", style: .green, showDot: true)
                    }
                }
                Text("自动汇总每场会议的待办事项，与记录详情及屏幕顶部悬浮胶囊实时同步。")
                    .font(.system(size: 13))
                    .foregroundStyle(AearTheme.secondaryInk(scheme))
            }

            Spacer(minLength: 10)

            Button {
                transcript.setFloatingTodoVisible(!todoState.isFloatingVisible)
            } label: {
                Label(
                    todoState.isFloatingVisible ? "关闭桌面悬浮" : "桌面悬浮待办",
                    systemImage: todoState.isFloatingVisible ? "pin.slash" : "rectangle.topthird.inset.filled"
                )
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(todoState.isFloatingVisible ? Color.white : AearTheme.ceruleanInk(scheme))
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(
                    todoState.isFloatingVisible ? AearTheme.cerulean : AearTheme.ceruleanTintFill(scheme),
                    in: Capsule()
                )
            }
            .buttonStyle(.plain)
            .help("在屏幕顶部显示 Liquid Glass 悬浮待办胶囊")

            Button {
                transcript.copyOpenTodosMarkdown()
                copiedNotice = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copiedNotice = false }
            } label: {
                Label(copiedNotice ? "已复制" : "复制清单", systemImage: copiedNotice ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(copiedNotice ? AearTheme.pineGreenInk(scheme) : AearTheme.neutralPillInk(scheme))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(
                        copiedNotice ? AearTheme.pineGreenTintFill(scheme) : AearTheme.subtleFill(scheme),
                        in: Capsule()
                    )
            }
            .buttonStyle(.plain)
        }
    }

    private var quickAddBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "plus")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(AearTheme.cerulean)
            TextField("手动添加一条待办，按回车保存…", text: $newTaskText)
                .textFieldStyle(.plain)
                .font(AearFont.callout)
                .onSubmit(submitNewTodo)
            if !newTaskText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Button("添加", action: submitNewTodo)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(AearTheme.cerulean, in: Capsule())
                    .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 7.5)
        .background(AearTheme.subtleFill(scheme), in: Capsule())
    }

    private func submitNewTodo() {
        let trimmed = newTaskText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        transcript.addManualTodo(trimmed)
        newTaskText = ""
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: filter == .done ? "checkmark.seal" : "checkmark.circle")
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(AearTheme.pineGreen.opacity(0.7))
            Text(filter == .open ? "目前没有未完成的待办" : "暂无待办记录")
                .font(AearFont.bodyMedium)
            Text("开启 AI 大模型后，每场会议结束会自动提取待办；也可以在上方随时手记。")
                .font(AearFont.callout)
                .foregroundStyle(AearTheme.secondaryInk(scheme))
        }
    }
}

private struct TodoListRowView: View {
    @Environment(\.colorScheme) private var scheme
    let item: TodoEntry
    let transcript: TranscriptController
    let isExpanded: Bool
    let onToggleSummary: () -> Void
    let onJumpToConversation: (ConversationSummaryRecord) -> Void
    let onJumpToMeeting: (_ day: String, _ startMS: Int64) -> Void

    @State private var isHovered = false
    @State private var copied = false

    var body: some View {
        HStack(alignment: .top, spacing: 11) {
            TahoeCheckbox(isChecked: item.isDone) {
                withAnimation(.easeInOut(duration: 0.15)) {
                    transcript.toggleTodo(item)
                }
            }
            .padding(.top, 3)

            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    if !item.owner.isEmpty && item.owner != "待定" {
                        TahoeTagPill(
                            text: item.isDone ? "已完成 · \(item.owner)" : item.owner,
                            style: item.isDone ? .green : (item.owner == "我" ? .blue : .neutral)
                        )
                    } else if item.isDone {
                        TahoeTagPill(text: "已完成", style: .green)
                    }

                    Text(item.task)
                        .font(.system(size: 14.5, weight: item.isDone ? .regular : .medium))
                        .foregroundStyle(item.isDone ? AearTheme.secondaryInk(scheme) : .primary)
                        .strikethrough(item.isDone, color: AearTheme.secondaryInk(scheme))
                        .lineSpacing(3.5)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }

                HStack(spacing: 8) {
                    Text(TranscriptController.shortDayLabel(for: item.day))
                        .font(.system(size: 12.5))
                        .foregroundStyle(AearTheme.secondaryInk(scheme))

                    if let title = item.sourceTitle, !title.isEmpty {
                        Button {
                            if transcript.summary(for: item) != nil {
                                onToggleSummary()
                            } else if let startMS = item.conversationStartMS {
                                onJumpToMeeting(item.day, startMS)
                            }
                        } label: {
                            HStack(spacing: 3) {
                                Text("来源 · \(title)")
                                    .font(.system(size: 12.5, weight: .medium))
                                    .lineLimit(1)
                                if transcript.summary(for: item) != nil || item.conversationStartMS != nil {
                                    Image(systemName: isExpanded ? "chevron.up" : "chevron.right")
                                        .font(.system(size: 9, weight: .semibold))
                                }
                            }
                            .foregroundStyle(AearTheme.ceruleanInk(scheme).opacity(item.isDone ? 0.65 : 1))
                        }
                        .buttonStyle(.plain)
                        .help(transcript.summary(for: item) != nil ? "点击展开或收起这场对话的 AI 总结" : "点击跳转到该场会议记录")
                    } else if !item.isAI {
                        Text("· 手动添加")
                            .font(.system(size: 12.5))
                            .foregroundStyle(AearTheme.secondaryInk(scheme))
                    }
                }

                if isExpanded, let summary = transcript.summary(for: item) {
                    VStack(alignment: .leading, spacing: 7) {
                        if !summary.summary.isEmpty {
                            Text(summary.summary)
                                .font(AearFont.callout)
                                .foregroundStyle(.primary.opacity(0.88))
                                .lineSpacing(4)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                        }
                        if !summary.keyPoints.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                ForEach(summary.keyPoints, id: \.self) { pt in
                                    HStack(alignment: .top, spacing: 6) {
                                        Text("·").foregroundStyle(AearTheme.cerulean)
                                        Text(pt)
                                            .font(AearFont.meta)
                                            .foregroundStyle(AearTheme.secondaryInk(scheme))
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                            }
                        }
                        HStack {
                            Spacer()
                            Button("查看完整对话与原话 ›") {
                                onJumpToConversation(summary)
                            }
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(AearTheme.ceruleanInk(scheme))
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(AearTheme.subtleFill(scheme), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                    .padding(.top, 4)
                }
            }

            Spacer(minLength: 8)

            HStack(spacing: 6) {
                if item.isAI {
                    Button {
                        transcript.playTodoAudio(item)
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "play.fill").font(.system(size: 8))
                            Text(DayTime.clockString(forMS: item.timeMS)).font(AearFont.mono)
                        }
                        .foregroundStyle(AearTheme.ceruleanInk(scheme))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(AearTheme.ceruleanTintFill(scheme), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("回听原话")
                }

                Button {
                    let payload = item.owner.isEmpty || item.owner == "待定" ? item.task : "\(item.owner)：\(item.task)"
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(payload, forType: .string)
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { copied = false }
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(copied ? AearTheme.pineGreen : AearTheme.secondaryInk(scheme))
                        .frame(width: 26, height: 26)
                }
                .buttonStyle(.plain)
                .opacity(isHovered || copied ? 1 : 0)
                .help("复制待办")

                Button {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        transcript.deleteTodo(item)
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(AearTheme.secondaryInk(scheme))
                        .frame(width: 26, height: 26)
                }
                .buttonStyle(.plain)
                .opacity(isHovered ? 1 : 0.25)
                .help("删除此待办")
            }
        }
        .padding(.vertical, 16)
        .contentShape(Rectangle())
        .onHover { hovering in
            if isHovered != hovering { isHovered = hovering }
        }
    }
}
