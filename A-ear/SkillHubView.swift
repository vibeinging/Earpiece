import AearCore
import AppKit
import SwiftUI

/// Dedicated Agent Skill hub: explains where 耳返 writes daily transcripts, lets users
/// edit `SKILL.md` directly, and install/export the `earpiece` Skill in one click.
struct SkillHubView: View {
    @ObservedObject var recorder: RecorderController
    @ObservedObject var transcript: TranscriptController

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Agent Skill")
                        .font(AearFont.pageTitle)
                    Text("耳返专注把录音与离线转写结构化落盘；可自由编辑 Skill 提示词，装好后任意外部 Agent 都能直接读取并总结。")
                        .font(AearFont.callout)
                        .foregroundStyle(.secondary)
                }

                SkillHubContent(recorder: recorder, transcript: transcript)
            }
            .padding(28)
        }
    }
}

/// Embeddable Agent Skill configuration cards (used inside Settings → Advanced Extensions).
struct SkillHubContent: View {
    @ObservedObject var recorder: RecorderController
    @ObservedObject var transcript: TranscriptController

    @State private var copiedDSHCommand = false
    @State private var draftSkill = ""
    @State private var copiedSkill = false
    @State private var savedFeedback = false
    @State private var showAdvancedPaths = false
    @State private var mcpStatusMessage: String?
    @State private var mcpStatusIsError = false
    @State private var isInstallingMCP = false
    @State private var copiedMCPJSON = false
    @State private var showMCPDetails = false

    private var mcpExecutablePath: String {
        let preferred = "/Applications/Earpiece.app/Contents/MacOS/Earpiece"
        if FileManager.default.isExecutableFile(atPath: preferred) {
            return preferred
        }
        return Bundle.main.executablePath ?? preferred
    }

    private var mcpJSONSnippet: String {
        """
        {
          "mcpServers": {
            "earpiece": {
              "command": "\(mcpExecutablePath)",
              "args": ["--mcp-server"]
            }
          }
        }
        """
    }

    private var hasUnsavedChanges: Bool {
        draftSkill != recorder.activeSkillMarkdown
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            dshPluginCard
            mcpServerCard

            GlassCard(cornerRadius: 16, padding: 20) {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        VStack(alignment: .leading, spacing: 5) {
                            Text("Agent Skill · 一键对接外部 Agent")
                                .font(AearFont.cardTitle)
                            Text("导出标准 Skill（含 SKILL.md 与纯 Python 只读查询脚本），让 Antigravity、Claude Code、Codex、ZCode 等直接读取和总结你的录音。")
                                .font(AearFont.callout)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }

                    HStack(spacing: 10) {
                        Button {
                            commitDraftIfNeeded()
                            recorder.installSkillToDefaultLocation()
                        } label: {
                            Label("安装到 ~/.agents/skills/earpiece", systemImage: "arrow.down.circle.fill")
                                .font(AearFont.calloutMedium)
                                .foregroundStyle(.white)
                                .padding(.horizontal, 15)
                                .padding(.vertical, 9)
                                .background(AearTheme.cerulean, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        }
                        .buttonStyle(.plain)

                        Button {
                            commitDraftIfNeeded()
                            recorder.exportSkillToFolder()
                        } label: {
                            Label("导出到文件夹…", systemImage: "folder.badge.plus")
                                .font(AearFont.calloutMedium)
                                .padding(.horizontal, 13)
                                .padding(.vertical, 9)
                                .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(AearTheme.glassBorder, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                    }

                    if let message = recorder.skillStatusMessage {
                        HStack(spacing: 6) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(AearTheme.cerulean)
                            Text(message)
                                .font(AearFont.callout)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }

                    Divider().opacity(0.45)

                    HStack(spacing: 8) {
                        Image(systemName: "lock.shield")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                        let days = max(transcript.syncedDaysCount, transcript.daySummaries.filter { $0.sentenceCount > 0 }.count)
                        Text("已自动同步 \(days) 天转写（含实时内容）· 外部 Agent 仅限只读访问")
                            .font(AearFont.meta)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("打开转写目录") {
                            recorder.revealTranscriptsDirectory()
                        }
                        .font(AearFont.metaMedium)
                        .buttonStyle(.plain)
                        .foregroundStyle(AearTheme.cerulean)
                    }

                    DisclosureGroup("查看数据路径（高级）", isExpanded: $showAdvancedPaths) {
                        VStack(alignment: .leading, spacing: 8) {
                            infoRow("每日转写目录", StorageLayout.transcriptsDirectory.path)
                            infoRow("SQLite 索引", StorageLayout.databaseURL.path)
                            infoRow("实时转写快照", StorageLayout.liveTranscriptURL.path)
                            infoRow("当前录音位置", recorder.currentStoragePath)
                        }
                        .padding(.top, 6)
                    }
                    .font(AearFont.meta)
                    .foregroundStyle(.secondary)
                }
            }

            GlassCard(cornerRadius: 16, padding: 20) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 8) {
                        Text("SKILL.md（可直接编辑）")
                            .font(AearFont.cardTitle)
                        if recorder.hasCustomSkillMarkdown {
                            Text("已自定义")
                                .font(AearFont.metaMedium)
                                .foregroundStyle(AearTheme.cerulean)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 2)
                                .background(AearTheme.ceruleanSoft, in: Capsule())
                        }
                        Spacer()

                        if hasUnsavedChanges {
                            Button {
                                saveDraft()
                            } label: {
                                Text("保存修改")
                                    .font(AearFont.metaMedium)
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .background(AearTheme.cerulean, in: Capsule())
                            }
                            .buttonStyle(.plain)
                        } else if savedFeedback {
                            Text("已保存")
                                .font(AearFont.metaMedium)
                                .foregroundStyle(AearTheme.cerulean)
                        }

                        if recorder.hasCustomSkillMarkdown || hasUnsavedChanges {
                            Button {
                                recorder.resetSkillMarkdownToDefault()
                                draftSkill = recorder.activeSkillMarkdown
                            } label: {
                                Text("恢复默认")
                                    .font(AearFont.metaMedium)
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(Color.primary.opacity(0.055), in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }

                        Button {
                            copy(draftSkill)
                            copiedSkill = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { copiedSkill = false }
                        } label: {
                            Label(copiedSkill ? "已复制" : "复制", systemImage: copiedSkill ? "checkmark" : "doc.on.doc")
                                .font(AearFont.metaMedium)
                                .foregroundStyle(AearTheme.cerulean)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 6)
                                .background(AearTheme.ceruleanSoft, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }

                    Text("可以直接按你的习惯修改总结风格、输出格式或额外指令；点击上方「安装」或「导出」时会自动写入修改后的内容。")
                        .font(AearFont.meta)
                        .foregroundStyle(.secondary)

                    TextEditor(text: $draftSkill)
                        .font(AearFont.mono)
                        .scrollContentBackground(.hidden)
                        .padding(10)
                        .frame(minHeight: 260, maxHeight: 360)
                        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(hasUnsavedChanges ? AearTheme.cerulean.opacity(0.45) : AearTheme.glassBorder, lineWidth: 1)
                        )
                }
            }
        }
        .onAppear {
            if draftSkill.isEmpty {
                draftSkill = recorder.activeSkillMarkdown
            }
        }
        .onChange(of: recorder.settings.storageLocation) { _, _ in
            if !recorder.hasCustomSkillMarkdown {
                draftSkill = recorder.activeSkillMarkdown
            }
        }
    }

    private func infoRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label)
                .font(AearFont.callout)
                .foregroundStyle(.secondary)
                .frame(width: 110, alignment: .leading)
            Text(value)
                .font(AearFont.mono)
                .textSelection(.enabled)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
        }
    }

    private func saveDraft() {
        recorder.saveCustomSkillMarkdown(draftSkill)
        savedFeedback = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { savedFeedback = false }
    }

    private func commitDraftIfNeeded() {
        if hasUnsavedChanges {
            recorder.saveCustomSkillMarkdown(draftSkill)
        }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private var dshPluginCard: some View {
        let command = "dsh plugin --profile web add -w @vibeinging/dsh-earpiece"
        return GlassCard(cornerRadius: 16, padding: 20) {
            VStack(alignment: .leading, spacing: 14) {
                Text("DSH 插件 · 给 DeepSeek Harness 装上本地耳朵")
                    .font(AearFont.cardTitle)
                Text("在终端运行下方命令，DSH 就能读取本机的实时转写和历史纪要，勾选耳返待办。配合 dsh-session-teams，还能把任务分给多个窗口并行处理。")
                    .font(AearFont.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(verbatim: command)
                    .font(AearFont.mono)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Button {
                    copy(command)
                    copiedDSHCommand = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { copiedDSHCommand = false }
                } label: {
                    Label(copiedDSHCommand ? "已复制" : "一键复制安装命令",
                          systemImage: copiedDSHCommand ? "checkmark" : "doc.on.doc")
                        .font(AearFont.calloutMedium)
                        .foregroundStyle(copiedDSHCommand ? AearTheme.pineGreen : AearTheme.cerulean)
                        .padding(.horizontal, 13)
                        .padding(.vertical, 9)
                        .background(AearTheme.ceruleanSoft, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                }
                .buttonStyle(.plain)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - MCP Server Integration Card

    private let mcpToolLabels = [
        "read_live_transcript",
        "search_meetings",
        "read_meeting",
        "search_by_speaker",
        "manage_todos",
        "manage_notes",
        "update_meeting_summary",
        "calendar",
        "schedule_reminder",
    ]

    private var mcpServerCard: some View {
        GlassCard(cornerRadius: 16, padding: 20) {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Text("MCP Server · 一键接入 Codex / Claude Code / Cursor")
                            .font(AearFont.cardTitle)
                        Text("9 个工具")
                            .font(AearFont.metaMedium)
                            .foregroundStyle(AearTheme.cerulean)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .background(AearTheme.ceruleanSoft, in: Capsule())
                    }
                    Text("将耳返以标准 stdio JSON-RPC 2.0 MCP Server 暴露给外部编码与办公 Agent：实时读取进行中的会议原话、跨会议检索、按人查原话、直接写入待办/速记/日历与系统提醒（修改实时同步回本窗口）。")
                        .font(AearFont.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 10) {
                    Button {
                        installMCP(for: .codex)
                    } label: {
                        HStack(spacing: 6) {
                            if isInstallingMCP {
                                ProgressView().controlSize(.mini)
                            } else {
                                Image(systemName: "terminal.fill")
                                    .font(.system(size: 12))
                            }
                            Text("一键接入 Codex")
                                .font(AearFont.calloutMedium)
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 15)
                        .padding(.vertical, 9)
                        .background(AearTheme.cerulean, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(isInstallingMCP)

                    Button {
                        installMCP(for: .claudeCode)
                    } label: {
                        Label("接入 Claude Code", systemImage: "sparkles")
                            .font(AearFont.calloutMedium)
                            .padding(.horizontal, 13)
                            .padding(.vertical, 9)
                            .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(AearTheme.glassBorder, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .disabled(isInstallingMCP)

                    Button {
                        copy(mcpJSONSnippet)
                        copiedMCPJSON = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { copiedMCPJSON = false }
                    } label: {
                        Label(copiedMCPJSON ? "已复制 JSON" : "复制通用 MCP JSON", systemImage: copiedMCPJSON ? "checkmark" : "doc.on.doc")
                            .font(AearFont.calloutMedium)
                            .foregroundStyle(copiedMCPJSON ? AearTheme.pineGreen : Color.primary)
                            .padding(.horizontal, 13)
                            .padding(.vertical, 9)
                            .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(AearTheme.glassBorder, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }

                if let mcpStatusMessage {
                    HStack(spacing: 6) {
                        Image(systemName: mcpStatusIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                            .foregroundStyle(mcpStatusIsError ? AearTheme.coralAmber : AearTheme.pineGreen)
                        Text(mcpStatusMessage)
                            .font(AearFont.callout)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }

                DisclosureGroup("查看 MCP 启动命令与工具列表", isExpanded: $showMCPDetails) {
                    VStack(alignment: .leading, spacing: 10) {
                        infoRow("Stdio 命令", "\(mcpExecutablePath) --mcp-server")
                        Text("已暴露工具：" + mcpToolLabels.joined(separator: " · "))
                            .font(AearFont.mono)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(mcpJSONSnippet)
                            .font(AearFont.mono)
                            .textSelection(.enabled)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .padding(.top, 6)
                }
                .font(AearFont.meta)
                .foregroundStyle(.secondary)
            }
        }
    }

    private enum MCPTarget {
        case codex
        case claudeCode
    }

    private func installMCP(for target: MCPTarget) {
        let exe = mcpExecutablePath
        isInstallingMCP = true
        mcpStatusMessage = nil
        mcpStatusIsError = false

        Task.detached(priority: .userInitiated) {
            let home = NSHomeDirectory()
            let candidates: [String]
            let displayName: String
            switch target {
            case .codex:
                displayName = "Codex"
                candidates = [
                    "/opt/homebrew/bin/codex",
                    "/usr/local/bin/codex",
                    "\(home)/.local/bin/codex",
                    "\(home)/.npm-global/bin/codex",
                ]
            case .claudeCode:
                displayName = "Claude Code"
                candidates = [
                    "/opt/homebrew/bin/claude",
                    "/usr/local/bin/claude",
                    "\(home)/.local/bin/claude",
                    "\(home)/.npm-global/bin/claude",
                ]
            }

            guard let cliPath = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
                await MainActor.run {
                    self.isInstallingMCP = false
                    self.mcpStatusIsError = true
                    self.mcpStatusMessage = "未在本机找到 \(displayName) 命令行；可点击「复制通用 MCP JSON」手动粘贴配置。"
                }
                return
            }

            func runCLI(_ args: [String]) -> (status: Int32, stderr: String) {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: cliPath)
                proc.arguments = args
                let errPipe = Pipe()
                proc.standardOutput = Pipe()
                proc.standardError = errPipe
                do {
                    try proc.run()
                    proc.waitUntilExit()
                    let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                    return (proc.terminationStatus, String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
                } catch {
                    return (-1, error.localizedDescription)
                }
            }

            switch target {
            case .codex:
                _ = runCLI(["mcp", "remove", "earpiece"])
                let res = runCLI(["mcp", "add", "earpiece", "--", exe, "--mcp-server"])
                await MainActor.run {
                    self.isInstallingMCP = false
                    if res.status == 0 {
                        self.mcpStatusIsError = false
                        self.mcpStatusMessage = "已成功接入 Codex MCP（server 名称：earpiece，重启或新开 Codex 会话即可生效）。"
                    } else {
                        self.mcpStatusIsError = true
                        self.mcpStatusMessage = "接入 Codex 失败：\(res.stderr.isEmpty ? "exit \(res.status)" : res.stderr)"
                    }
                }
            case .claudeCode:
                _ = runCLI(["mcp", "remove", "-s", "user", "earpiece"])
                let res = runCLI(["mcp", "add", "-s", "user", "earpiece", "--", exe, "--mcp-server"])
                await MainActor.run {
                    self.isInstallingMCP = false
                    if res.status == 0 {
                        self.mcpStatusIsError = false
                        self.mcpStatusMessage = "已成功接入 Claude Code MCP（user scope：earpiece）。"
                    } else {
                        self.mcpStatusIsError = true
                        self.mcpStatusMessage = "接入 Claude Code 失败：\(res.stderr.isEmpty ? "exit \(res.status)" : res.stderr)"
                    }
                }
            }
        }
    }
}
