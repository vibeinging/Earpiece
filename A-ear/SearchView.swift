import AearCore
import AppKit
import SwiftUI

/// Pure Tahoe Spatial Glass cross-day full-text search sheet (`⌘K`).
struct SearchView: View {
    @Environment(\.colorScheme) private var scheme
    let transcript: TranscriptController
    @ObservedObject var search: SearchUIState
    var onJumpToTimeline: () -> Void
    var onClose: () -> Void = {}

    @FocusState private var queryFocused: Bool

    private let dayRanges: [(label: String, days: Int)] = [
        ("近 7 天", 7),
        ("近 30 天", 30),
        ("全部时间", 0),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("全局搜索")
                        .font(AearFont.sectionTitle)
                    Spacer()
                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(AearTheme.secondaryInk(scheme))
                            .frame(width: 26, height: 26)
                            .background(AearTheme.subtleFill(scheme), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.escape, modifiers: [])
                }

                HStack(spacing: 9) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(AearTheme.secondaryInk(scheme))
                    TextField("搜索说过的话、会议结论、待办或关键词…", text: $search.query)
                        .textFieldStyle(.plain)
                        .font(AearFont.body)
                        .focused($queryFocused)
                        .onSubmit { transcript.runSearch() }
                    if search.isSearching {
                        ProgressView().controlSize(.small)
                    } else if !search.query.isEmpty {
                        Button { search.query = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(AearTheme.secondaryInk(scheme))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 13)
                .padding(.vertical, 10)
                .background(AearTheme.subtleFill(scheme), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 7) {
                        ForEach(dayRanges, id: \.days) { item in
                            filterChip(item.label, selected: search.daysLimit == item.days) {
                                search.daysLimit = item.days
                            }
                        }

                        if !transcript.speakers.isEmpty {
                            Rectangle()
                                .fill(AearTheme.hairline(scheme))
                                .frame(width: 1, height: 14)
                            filterChip("所有说话人", selected: search.speakerID == nil) {
                                search.speakerID = nil
                            }
                            ForEach(transcript.speakers) { speaker in
                                filterChip(speaker.name, selected: search.speakerID == speaker.id) {
                                    search.speakerID = speaker.id
                                }
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 22)
            .padding(.top, 20)
            .padding(.bottom, 14)

            Rectangle()
                .fill(AearTheme.hairline(scheme))
                .frame(height: 1)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if !search.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text("找到 \(search.hits.count) 条匹配记录")
                            .font(.system(size: 12))
                            .foregroundStyle(AearTheme.secondaryInk(scheme))
                            .padding(.top, 12)
                            .padding(.bottom, 4)

                        ForEach(Array(search.hits.enumerated()), id: \.element.id) { index, hit in
                            hitRow(hit)
                            if index < search.hits.count - 1 {
                                Rectangle()
                                    .fill(AearTheme.hairline(scheme))
                                    .frame(height: 1)
                            }
                        }
                    }
                }
                .padding(.horizontal, 22)
                .padding(.bottom, 20)
            }
            .overlay {
                if search.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "text.magnifyingglass")
                            .font(.system(size: 28, weight: .light))
                            .foregroundStyle(AearTheme.cerulean.opacity(0.6))
                        Text("输入关键词（支持空格多词）跨天搜原话、AI 纪要、待办与速记")
                            .font(AearFont.callout)
                            .foregroundStyle(AearTheme.secondaryInk(scheme))
                    }
                } else if !search.isSearching && search.hits.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "doc.text.magnifyingglass")
                            .font(.system(size: 28, weight: .light))
                            .foregroundStyle(AearTheme.secondaryInk(scheme).opacity(0.7))
                        Text("没有找到包含「\(search.query)」的记录")
                            .font(AearFont.callout)
                            .foregroundStyle(AearTheme.secondaryInk(scheme))
                    }
                }
            }
        }
        .background(AearTheme.canvasBackground(scheme))
        .onAppear {
            queryFocused = true
        }
    }

    private func hitRow(_ hit: GlobalSearchHit) -> some View {
        Button {
            switch hit.kind {
            case .segment:
                if let seg = hit.segment {
                    transcript.jumpToConversation(day: seg.day, conversationStartMS: nil, playSegment: seg)
                } else {
                    transcript.jumpToConversation(day: hit.day, conversationStartMS: hit.conversationStartMS)
                }
            case .todo:
                transcript.jumpToConversation(day: hit.day, conversationStartMS: hit.conversationStartMS, playSegment: hit.segment)
            case .summary, .note:
                transcript.jumpToConversation(day: hit.day, conversationStartMS: hit.conversationStartMS)
            }
            onJumpToTimeline()
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text("\(hit.day)  \(DayTime.clockString(forMS: hit.timeMS))")
                        .font(AearFont.mono)
                        .foregroundStyle(AearTheme.ceruleanInk(scheme))
                        .monospacedDigit()

                    switch hit.kind {
                    case .summary:
                        TahoeTagPill(text: "AI 纪要", style: .blue, symbol: "sparkles")
                    case .todo:
                        TahoeTagPill(text: "待办", style: .green, symbol: "checkmark.circle")
                    case .note:
                        TahoeTagPill(text: "速记", style: .orange, symbol: "pin.fill")
                    case .segment:
                        if let speaker = hit.speakerLabel {
                            SpeakerPill(speakerID: hit.speakerID, label: speaker)
                        }
                    }

                    Spacer()

                    Label(hit.segment != nil ? "回听原音" : "查看记录",
                          systemImage: hit.segment != nil ? "play.circle" : "arrow.right")
                        .font(.system(size: 12))
                        .foregroundStyle(AearTheme.secondaryInk(scheme))
                }

                if !hit.title.isEmpty && hit.kind != .segment {
                    highlightedText(hit.title, query: search.query)
                        .font(AearFont.calloutMedium)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }

                highlightedText(hit.snippet, query: search.query)
                    .font(hit.kind == .summary ? AearFont.callout : .system(size: 14.5))
                    .foregroundStyle(hit.kind == .summary ? AearTheme.secondaryInk(scheme) : .primary)
                    .lineSpacing(3.5)
                    .lineLimit(hit.kind == .summary ? 3 : 4)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, 13)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("拷贝内容") {
                let text = hit.segment.map(TranscriptController.formatSegment) ?? (hit.title.isEmpty ? hit.snippet : "\(hit.title)\n\(hit.snippet)")
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
        }
    }

    private func filterChip(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: selected ? .semibold : .medium))
                .foregroundStyle(selected ? AearTheme.ceruleanInk(scheme) : AearTheme.secondaryInk(scheme))
                .padding(.horizontal, 11)
                .padding(.vertical, 5)
                .background(selected ? AearTheme.ceruleanTintFill(scheme) : AearTheme.subtleFill(scheme), in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private func highlightedText(_ text: String, query: String) -> Text {
        let tokens = query
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
        guard !tokens.isEmpty else { return Text(text) }
        var attributed = AttributedString(text)
        for token in tokens {
            var searchStart = attributed.startIndex
            while searchStart < attributed.endIndex,
                  let range = attributed[searchStart..<attributed.endIndex].range(of: token, options: .caseInsensitive) {
                attributed[range].backgroundColor = AearTheme.ceruleanTintFill(scheme)
                attributed[range].foregroundColor = AearTheme.ceruleanInk(scheme)
                searchStart = range.upperBound
            }
        }
        return Text(attributed)
    }
}
