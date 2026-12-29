import AearCore
import AppKit
import SwiftUI

/// Borderless floating panel that stays above all Spaces and can accept keyboard input
/// for quick-adding todos without stealing full app activation unless clicked.
private final class FloatingTodoWindow: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Shared state so `FloatingTodoPanelController` and SwiftUI animate in lockstep
/// without ever stretching the collapsed pill to the expanded window frame.
@MainActor
private final class FloatingTodoOverlayState: ObservableObject {
    @Published var isExpanded = false
}

/// Manages the top-of-screen Liquid Glass floating Todo List overlay (`#pill` + `#pending` in `dir-3.html`):
/// 1. Hover mode: docks as a slim optical glass capsule (`耳返待办 · N`) under the menu bar and expands on hover.
/// 2. Pinned mode: stays expanded as a draggable Liquid Glass card floating on screen.
@MainActor
final class FloatingTodoPanelController {
    private let transcript: TranscriptController
    private let overlayState = FloatingTodoOverlayState()
    private var panel: FloatingTodoWindow?
    private var isPinned = false
    private var collapseWork: DispatchWorkItem?
    private var shrinkFrameWork: DispatchWorkItem?

    private let collapsedSize = NSSize(width: 174, height: 38)
    private let expandedSize = NSSize(width: 396, height: 416)

    init(transcript: TranscriptController) {
        self.transcript = transcript
    }

    func show(pinned: Bool) {
        cancelTimers()
        isPinned = pinned
        overlayState.isExpanded = pinned
        let win = ensurePanel()
        win.isMovableByWindowBackground = pinned
        applyFrame(expanded: pinned, recenterTop: true)
        win.orderFrontRegardless()
    }

    func hide() {
        cancelTimers()
        overlayState.isExpanded = false
        panel?.orderOut(nil)
    }

    func updateMode(pinned: Bool) {
        cancelTimers()
        isPinned = pinned
        guard let win = panel else { return }
        win.isMovableByWindowBackground = pinned
        if pinned {
            applyFrame(expanded: true, recenterTop: false)
            withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
                overlayState.isExpanded = true
            }
        } else {
            withAnimation(.easeInOut(duration: 0.16)) {
                overlayState.isExpanded = false
            }
            scheduleFrameShrink(recenterTop: true)
        }
    }

    fileprivate func setHovering(_ hovering: Bool, keepOpen: Bool) {
        guard !isPinned else { return }
        cancelTimers()
        if hovering || keepOpen {
            if !overlayState.isExpanded {
                applyFrame(expanded: true, recenterTop: false)
                withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
                    overlayState.isExpanded = true
                }
            }
        } else {
            let work = DispatchWorkItem { [weak self] in
                guard let self, !self.isPinned else { return }
                withAnimation(.easeInOut(duration: 0.16)) {
                    self.overlayState.isExpanded = false
                }
                self.scheduleFrameShrink(recenterTop: false)
            }
            collapseWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.28, execute: work)
        }
    }

    private func scheduleFrameShrink(recenterTop: Bool) {
        shrinkFrameWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.overlayState.isExpanded else { return }
            self.applyFrame(expanded: false, recenterTop: recenterTop)
        }
        shrinkFrameWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: work)
    }

    private func cancelTimers() {
        collapseWork?.cancel()
        collapseWork = nil
        shrinkFrameWork?.cancel()
        shrinkFrameWork = nil
    }

    private func ensurePanel() -> FloatingTodoWindow {
        if let panel { return panel }
        let win = FloatingTodoWindow(
            contentRect: NSRect(origin: .zero, size: collapsedSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        win.isOpaque = false
        win.backgroundColor = .clear
        win.hasShadow = true
        win.level = .floating
        win.hidesOnDeactivate = false
        win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        win.isMovableByWindowBackground = isPinned

        let host = NSHostingView(
            rootView: FloatingTodoPanelContent(
                transcript: transcript,
                todoState: transcript.todoState,
                state: overlayState,
                collapsedSize: collapsedSize,
                expandedSize: expandedSize,
                onHoverChanged: { [weak self] hovering, keepOpen in
                    self?.setHovering(hovering, keepOpen: keepOpen)
                }
            )
        )
        win.contentView = host
        panel = win
        return win
    }

    private func applyFrame(expanded: Bool, recenterTop: Bool) {
        guard let win = panel else { return }
        let targetSize = expanded ? expandedSize : collapsedSize
        let screen = win.screen ?? NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let targetOrigin: NSPoint
        if recenterTop || win.frame.width == 0 {
            let x = visible.midX - targetSize.width / 2
            let y = visible.maxY - targetSize.height - 8
            targetOrigin = NSPoint(x: round(x), y: round(y))
        } else {
            let midX = win.frame.midX
            let topY = win.frame.maxY
            let rawX = midX - targetSize.width / 2
            let clampedX = min(max(rawX, visible.minX + 8), visible.maxX - targetSize.width - 8)
            let clampedY = max(visible.minY + 8, topY - targetSize.height)
            targetOrigin = NSPoint(x: round(clampedX), y: round(clampedY))
        }

        win.setFrame(NSRect(origin: targetOrigin, size: targetSize), display: true)
    }
}

private struct FloatingTodoPanelContent: View {
    @Environment(\.colorScheme) private var scheme
    let transcript: TranscriptController
    @ObservedObject var todoState: TodoUIState
    @ObservedObject var state: FloatingTodoOverlayState
    let collapsedSize: NSSize
    let expandedSize: NSSize
    let onHoverChanged: (Bool, Bool) -> Void

    private enum Tab: Hashable {
        case open
        case done
    }

    @State private var activeTab: Tab = .open
    @State private var selectedTodoID: String?
    @State private var isHovering = false
    @State private var newTask = ""
    @FocusState private var inputFocused: Bool

    private var selectedTodo: TodoEntry? {
        guard let id = selectedTodoID else { return nil }
        return todoState.todos.first { $0.id == id }
    }

    private var openTodos: [TodoEntry] { todoState.openTodos }
    private var doneTodos: [TodoEntry] { todoState.doneTodos }
    private var visibleTodos: [TodoEntry] { activeTab == .open ? openTodos : doneTodos }

    var body: some View {
        ZStack(alignment: .top) {
            if state.isExpanded {
                expandedCard
                    .frame(width: expandedSize.width, height: expandedSize.height)
                    .transition(.opacity.combined(with: .scale(scale: 0.94, anchor: .top)))
            } else {
                collapsedPill
                    .frame(width: collapsedSize.width, height: collapsedSize.height)
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onHover { hovering in
            isHovering = hovering
            onHoverChanged(hovering, inputFocused)
        }
        .onChange(of: inputFocused) { _, focused in
            onHoverChanged(isHovering, focused)
        }
    }

    private var collapsedPill: some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.circle")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(openTodos.isEmpty ? AearTheme.pineGreen : AearTheme.cerulean)
            Text(openTodos.isEmpty ? "耳返待办 · 已清空" : "耳返待办 · \(openTodos.count)")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(.primary)
                .monospacedDigit()
            Image(systemName: "chevron.down")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(AearTheme.secondaryInk(scheme))
        }
        .padding(.horizontal, 14)
        .frame(width: collapsedSize.width, height: collapsedSize.height)
        .tahoeLiquidGlassCapsule()
    }

    private var expandedCard: some View {
        Group {
            if let item = selectedTodo, let summary = transcript.summary(for: item) {
                detailCard(item: item, summary: summary)
            } else {
                listCard
            }
        }
        .padding(16)
        .frame(width: expandedSize.width, height: expandedSize.height)
        .tahoeLiquidGlass(cornerRadius: 22)
    }

    private var listCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Top bar
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(AearTheme.cerulean)
                Text("耳返待办")
                    .font(.system(size: 15, weight: .semibold))
                if !openTodos.isEmpty {
                    TahoeTagPill(text: "\(openTodos.count)", style: .blue)
                }

                Spacer()

                windowControls
            }

            // Soft borderless quick-add bar
            HStack(spacing: 7) {
                Image(systemName: "plus")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(AearTheme.cerulean)
                TextField("快速记一条待办，回车添加…", text: $newTask)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13.5))
                    .focused($inputFocused)
                    .onSubmit(submitQuickTodo)
                if !newTask.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Button("添加", action: submitQuickTodo)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 3.5)
                        .background(AearTheme.cerulean, in: Capsule())
                        .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 7)
            .background(AearTheme.subtleFill(scheme), in: RoundedRectangle(cornerRadius: 11, style: .continuous))

            // Todo list
            if visibleTodos.isEmpty {
                VStack(spacing: 7) {
                    Spacer()
                    Image(systemName: activeTab == .open ? "checkmark.seal" : "tray")
                        .font(.system(size: 24, weight: .light))
                        .foregroundStyle(AearTheme.pineGreen.opacity(0.75))
                    Text(activeTab == .open ? "待办已全部清空" : "还没有已完成的待办")
                        .font(AearFont.callout)
                        .foregroundStyle(AearTheme.secondaryInk(scheme))
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(visibleTodos.enumerated()), id: \.element.id) { index, item in
                            FloatingTodoRowView(
                                item: item,
                                transcript: transcript,
                                subtitle: compactSubtitle(for: item),
                                onSelectSummary: {
                                    guard item.isAI, transcript.summary(for: item) != nil else { return }
                                    withAnimation(.easeInOut(duration: 0.16)) {
                                        selectedTodoID = item.id
                                    }
                                }
                            )
                            if index < visibleTodos.count - 1 {
                                Rectangle()
                                    .fill(AearTheme.hairline(scheme))
                                    .frame(height: 1)
                                    .padding(.leading, 30)
                            }
                        }
                    }
                    .padding(.top, 2)
                    .padding(.bottom, 12)
                }
            }

            Rectangle()
                .fill(AearTheme.hairline(scheme))
                .frame(height: 1)

            HStack(spacing: 8) {
                TahoeSegmentedControl(
                    options: [
                        .init(value: Tab.open, title: "待办 \(openTodos.count)"),
                        .init(value: Tab.done, title: "已完成 \(doneTodos.count)"),
                    ],
                    selection: $activeTab,
                    compact: true,
                    equalWidth: false
                )

                Spacer()

                if activeTab == .done && !doneTodos.isEmpty {
                    Text("点勾选框可恢复")
                        .font(.system(size: 11))
                        .foregroundStyle(AearTheme.secondaryInk(scheme))
                } else if activeTab == .open && !openTodos.isEmpty {
                    Text("点待办看纪要")
                        .font(.system(size: 11))
                        .foregroundStyle(AearTheme.secondaryInk(scheme))
                }
            }
        }
    }

    private var windowControls: some View {
        HStack(spacing: 6) {
            Button {
                transcript.setFloatingTodoPinned(!todoState.isFloatingPinned)
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: todoState.isFloatingPinned ? "pin.fill" : "pin")
                        .font(.system(size: 10, weight: .semibold))
                    Text(todoState.isFloatingPinned ? "已固定" : "固定")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .foregroundStyle(todoState.isFloatingPinned ? Color.white : AearTheme.secondaryInk(scheme))
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    todoState.isFloatingPinned ? AearTheme.cerulean : AearTheme.neutralPillFill(scheme),
                    in: Capsule()
                )
            }
            .buttonStyle(.plain)
            .help(todoState.isFloatingPinned ? "切回顶部悬停展开模式" : "固定显示在桌面（支持拖动）")

            Button {
                transcript.setFloatingTodoVisible(false)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(AearTheme.secondaryInk(scheme))
                    .frame(width: 24, height: 24)
                    .background(AearTheme.neutralPillFill(scheme), in: Circle())
            }
            .buttonStyle(.plain)
            .help("隐藏桌面悬浮待办")
        }
    }

    private func detailCard(item: TodoEntry, summary: ConversationSummaryRecord) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        selectedTodoID = nil
                    }
                } label: {
                    Label("返回待办", systemImage: "chevron.left")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(AearTheme.ceruleanInk(scheme))
                }
                .buttonStyle(.plain)

                Spacer()
                windowControls
            }

            HStack(alignment: .top, spacing: 9) {
                TahoeCheckbox(isChecked: item.isDone) {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        transcript.toggleTodo(item)
                    }
                }
                .padding(.top, 1)

                Text(item.task)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(item.isDone ? AearTheme.secondaryInk(scheme) : .primary)
                    .strikethrough(item.isDone, color: AearTheme.secondaryInk(scheme))
                    .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: 4)

                Button {
                    transcript.playTodoAudio(item)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "play.fill").font(.system(size: 8))
                        Text(DayTime.clockString(forMS: item.timeMS)).font(.system(size: 11, design: .monospaced))
                    }
                    .foregroundStyle(AearTheme.ceruleanInk(scheme))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(AearTheme.ceruleanTintFill(scheme), in: Capsule())
                }
                .buttonStyle(.plain)
                .help("回听原话")
            }
            .padding(11)
            .background(AearTheme.subtleFill(scheme), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(summary.title)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                        Text("\(TranscriptController.shortDayLabel(for: summary.day)) · \(shortClock(summary.conversationStartMS)) – \(shortClock(summary.conversationEndMS))")
                            .font(.system(size: 11.5))
                            .foregroundStyle(AearTheme.secondaryInk(scheme))
                            .monospacedDigit()
                    }

                    if !summary.summary.isEmpty {
                        Text(summary.summary)
                            .font(.system(size: 13))
                            .foregroundStyle(.primary.opacity(0.9))
                            .lineSpacing(4)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }

                    if !summary.keyPoints.isEmpty {
                        VStack(alignment: .leading, spacing: 5) {
                            Text("核心要点")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(AearTheme.secondaryInk(scheme))
                            ForEach(summary.keyPoints, id: \.self) { point in
                                HStack(alignment: .top, spacing: 6) {
                                    Text("·")
                                        .font(.system(size: 13, weight: .bold))
                                        .foregroundStyle(AearTheme.cerulean)
                                    Text(point)
                                        .font(.system(size: 12.5))
                                        .foregroundStyle(AearTheme.secondaryInk(scheme))
                                        .lineSpacing(3)
                                        .fixedSize(horizontal: false, vertical: true)
                                        .textSelection(.enabled)
                                }
                            }
                        }
                    }
                }
                .padding(.vertical, 2)
                .padding(.bottom, 8)
            }
        }
    }

    private func shortClock(_ ms: Int64) -> String {
        String(DayTime.clockString(forMS: ms).prefix(5))
    }

    private func compactSubtitle(for item: TodoEntry) -> String? {
        var parts: [String] = []
        if !item.owner.isEmpty && item.owner != "待定" {
            parts.append(item.owner)
        }
        if let title = item.sourceTitle, !title.isEmpty {
            parts.append(title)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func submitQuickTodo() {
        let trimmed = newTask.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        transcript.addManualTodo(trimmed)
        newTask = ""
    }
}

private struct FloatingTodoRowView: View {
    @Environment(\.colorScheme) private var scheme
    let item: TodoEntry
    let transcript: TranscriptController
    let subtitle: String?
    let onSelectSummary: () -> Void

    @State private var isHovered = false

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            TahoeCheckbox(isChecked: item.isDone) {
                withAnimation(.easeInOut(duration: 0.16)) {
                    transcript.toggleTodo(item)
                }
            }
            .padding(.top, 2)

            Button(action: onSelectSummary) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.task)
                        .font(.system(size: 13.5, weight: item.isDone ? .regular : .medium))
                        .foregroundStyle(item.isDone ? AearTheme.secondaryInk(scheme) : .primary)
                        .strikethrough(item.isDone, color: AearTheme.secondaryInk(scheme))
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .multilineTextAlignment(.leading)

                    if let subtitle {
                        HStack(spacing: 3) {
                            Text(subtitle)
                                .font(.system(size: 11.5))
                                .foregroundStyle(AearTheme.secondaryInk(scheme).opacity(item.isDone ? 0.6 : 0.9))
                                .lineLimit(1)
                            if item.isAI && isHovered {
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 8.5, weight: .semibold))
                                    .foregroundStyle(AearTheme.cerulean)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(item.isAI ? "点击查看所属对话的完整总结与要点" : "")

            Spacer(minLength: 4)

            if isHovered {
                HStack(spacing: 4) {
                    if item.isAI {
                        Button {
                            transcript.playTodoAudio(item)
                        } label: {
                            Image(systemName: "play.fill")
                                .font(.system(size: 9))
                                .foregroundStyle(AearTheme.ceruleanInk(scheme))
                                .frame(width: 22, height: 22)
                                .background(AearTheme.ceruleanTintFill(scheme), in: Circle())
                        }
                        .buttonStyle(.plain)
                        .help("回听原话（\(DayTime.clockString(forMS: item.timeMS))）")
                    }

                    Button {
                        withAnimation(.easeInOut(duration: 0.14)) {
                            transcript.deleteTodo(item)
                        }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(AearTheme.secondaryInk(scheme))
                            .frame(width: 22, height: 22)
                            .background(AearTheme.neutralPillFill(scheme), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .help("移除这条待办")
                }
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 9)
        .background(
            isHovered ? AearTheme.subtleFill(scheme) : Color.clear,
            in: RoundedRectangle(cornerRadius: 9, style: .continuous)
        )
        .contentShape(Rectangle())
        .onHover { hovering in
            if isHovered != hovering { isHovered = hovering }
        }
    }
}
