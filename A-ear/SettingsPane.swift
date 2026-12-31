import AearAudio
import AearCore
import SwiftUI

/// Grouped Liquid Glass settings workspace with generous readable typography,
/// in-app input device selector + live mic level meter, storage settings, and speaker voiceprint management.
struct SettingsPane: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var controller: RecorderController
    @ObservedObject var transcript: TranscriptController
    @ObservedObject var copilot: CopilotCoordinator
    @ObservedObject var updater: AppUpdateController

    @State private var accessibilityTrusted = MeetingWindowInspector.isAccessibilityTrusted()
    @State private var newSpeakerName = ""
    @State private var showEvents = false
    @State private var enrollingSpeaker: SpeakerRecord?
    @State private var onlineAPIKey = ""
    @State private var apiKeySaved = false
    @State private var llmAPIKey = ""
    @State private var llmKeySaved = false
    @State private var showCopilotAdvanced = false
    @State private var showLLMAutomation = false
    @State private var showLLMRequestAdvanced = false
    @State private var llmTemperatureText = ""
    @State private var showSilentAudioAdvanced = false
    @State private var selectedTab: SettingsTab = .intelligence

    private enum SettingsTab: String, CaseIterable, Identifiable {
        case intelligence
        case recording
        case storage
        case advanced

        var id: String { rawValue }

        var title: String {
            switch self {
            case .intelligence: return "备战与 AI"
            case .recording: return "录音与通话"
            case .storage: return "存储与更新"
            case .advanced: return "Agent 与 MCP"
            }
        }

        var symbol: String {
            switch self {
            case .intelligence: return "sparkles"
            case .recording: return "mic.fill"
            case .storage: return "externaldrive.fill"
            case .advanced: return "puzzlepiece.extension"
            }
        }
    }

    private enum RetentionChoice: Hashable {
        case days(Int?)
        case custom
    }

    var body: some View {
        VStack(spacing: 0) {
            // Clean Pure Tahoe header + pill segmented control
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .center) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("会前备战与设置")
                            .font(AearFont.heroTitle)
                        Text("所有配置即时生效，录音、声纹与纪要默认仅保存在你的本机设备。")
                            .font(.system(size: 13))
                            .foregroundStyle(AearTheme.secondaryInk(scheme))
                    }
                    Spacer()
                    Button {
                        openWindow(id: AearApp.onboardingWindowID)
                    } label: {
                        Label("新手引导", systemImage: "sparkles")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(AearTheme.neutralPillInk(scheme))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(AearTheme.subtleFill(scheme), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }

                TahoeSegmentedControl(
                    options: SettingsTab.allCases.map { tab in
                        .init(
                            value: tab,
                            title: tab.title,
                            symbol: tab.symbol,
                            showDot: tab == .storage && updater.availableRelease != nil
                        )
                    },
                    selection: $selectedTab,
                    equalWidth: false
                )
            }
            .frame(maxWidth: 820, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 38)
            .padding(.top, 26)
            .padding(.bottom, 16)

            Rectangle()
                .fill(AearTheme.hairline(scheme))
                .frame(height: 1)

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    switch selectedTab {
                    case .intelligence:
                        WorkspaceProfilesCard(copilot: copilot)
                        CloudDocsIntegrationCard(copilot: copilot)
                        copilotCard
                        aiModelCard
                        speakersCard
                    case .recording:
                        recordingCard
                        senseVoiceCard
                    case .storage:
                        softwareUpdateCard
                        storageCard
                        retentionAndTranscriptionCard
                    case .advanced:
                        SkillHubContent(recorder: controller, transcript: transcript)
                        eventsCard
                    }
                }
                .frame(maxWidth: 820, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 38)
                .padding(.vertical, 22)
            }
        }
        .background(AearTheme.canvasBackground(scheme))
        .tint(AearTheme.cerulean)
        .task {
            controller.refreshInputDevices()
            transcript.refreshSenseVoiceModelStatus()
            transcript.refreshVoiceprintModelStatus()
            transcript.loadSpeakers()
            if updater.pendingOpenUpdateTab {
                selectedTab = .storage
                updater.pendingOpenUpdateTab = false
            }
            let (loadedOnline, loadedLLM) = await Task.detached(priority: .utility) {
                (
                    KeychainSecret.load(account: OnlineDiarizer.keychainAccount) ?? "",
                    KeychainSecret.load(account: LLMClient.keychainAccount) ?? ""
                )
            }.value
            if onlineAPIKey.isEmpty { onlineAPIKey = loadedOnline }
            if llmAPIKey.isEmpty { llmAPIKey = loadedLLM }
        }
        .onAppear {
            if controller.requestedSettingsTab == "recording" {
                selectedTab = .recording
                controller.requestedSettingsTab = nil
            }
        }
        .onChange(of: controller.requestedSettingsTab) { _, target in
            if target == "recording" {
                selectedTab = .recording
                controller.requestedSettingsTab = nil
            }
        }
        .onChange(of: updater.pendingOpenUpdateTab) { _, shouldOpen in
            if shouldOpen {
                selectedTab = .storage
                updater.pendingOpenUpdateTab = false
            }
        }
        .sheet(item: $enrollingSpeaker) { speaker in
            VoiceEnrollmentSheet(speaker: speaker, recorder: controller, transcript: transcript)
        }
    }

    // MARK: - Recording & Input Device Card

    private var aiModelCard: some View {
        GlassCard(cornerRadius: 16, padding: 20) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    cardTitle("AI 大模型（融合纠错与纪要）", symbol: "sparkles")
                    Spacer()
                    if controller.settings.llm.enabled {
                        let ready = controller.settings.llm.isReady(apiKey: llmAPIKey)
                        Text(ready ? (controller.settings.llm.preset == .ollama ? "本机离线模式" : "已配置") : "待填 Key")
                            .font(AearFont.meta)
                            .foregroundStyle(ready ? AearTheme.cerulean : .orange)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background((ready ? AearTheme.cerulean : Color.orange).opacity(0.14), in: Capsule())
                    }
                }

                Toggle("启用 App 内置 AI 大模型", isOn: setting(\.llm.enabled))
                    .font(AearFont.body)
                    .toggleStyle(.switch)

                Text("使用你自己的 API Key（或本机 Ollama），在电脑通话挂断或日常对话结束后自动整理纪要、提取可回听待办，并支持同音错字智能纠错。")
                    .font(AearFont.meta)
                    .foregroundStyle(.secondary)

                if controller.settings.llm.enabled {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text("服务预设")
                                .font(AearFont.body)
                            Spacer()
                            Picker("", selection: llmPresetBinding) {
                                ForEach(LLMPreset.allCases, id: \.self) { preset in
                                    Text(preset.label).tag(preset)
                                }
                            }
                            .labelsHidden()
                            .controlSize(.large)
                            .frame(width: 220)
                        }

                        HStack(spacing: 10) {
                            Text("Base URL")
                                .font(AearFont.callout)
                                .frame(width: 82, alignment: .leading)
                            TextField(controller.settings.llm.preset.defaultBaseURL, text: setting(\.llm.baseURL))
                                .textFieldStyle(.roundedBorder)
                                .font(AearFont.mono)
                        }

                        HStack(spacing: 10) {
                            Text("主模型")
                                .font(AearFont.callout)
                                .frame(width: 82, alignment: .leading)
                            TextField(controller.settings.llm.preset.defaultModel, text: setting(\.llm.model))
                                .textFieldStyle(.roundedBorder)
                                .font(AearFont.mono)
                        }
                        Text("用于会后五段式纪要与会前深度备战。")
                            .font(AearFont.meta)
                            .foregroundStyle(.secondary)
                            .padding(.leading, 92)

                        HStack(spacing: 10) {
                            Text("极速提词")
                                .font(AearFont.callout)
                                .frame(width: 82, alignment: .leading)
                            TextField(
                                controller.settings.llm.preset.defaultFastCopilotModel.isEmpty
                                    ? "可选，留空同主模型（建议非思考 Flash 模型）"
                                    : "推荐：\(controller.settings.llm.preset.defaultFastCopilotModel)",
                                text: setting(\.llm.copilotModel)
                            )
                            .textFieldStyle(.roundedBorder)
                            .font(AearFont.mono)

                            let recommendedFast = controller.settings.llm.preset.defaultFastCopilotModel
                            if !recommendedFast.isEmpty && controller.settings.llm.copilotModel != recommendedFast {
                                Button("用 \(recommendedFast)") {
                                    controller.updateSettings { $0.llm.copilotModel = recommendedFast }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }

                        if LLMSettings.isLikelySlowReasoningModel(controller.settings.llm.effectiveCopilotModel) {
                            HStack(alignment: .top, spacing: 6) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.orange)
                                Text("当前实时提词模型「\(controller.settings.llm.effectiveCopilotModel)」属于推理思考模型，首字通常需 8～20 秒易跟不上对话节奏。建议在「极速提词」槽位改填非思考极速模型（如 deepseek-chat / qwen-turbo / flash）。")
                                    .font(AearFont.meta)
                                    .foregroundStyle(.orange)
                            }
                            .padding(.leading, 92)
                        }

                        if controller.settings.llm.requiresAPIKey {
                            HStack(spacing: 10) {
                                Text("API Key")
                                    .font(AearFont.callout)
                                    .frame(width: 82, alignment: .leading)
                                SecureField("仅保存在系统钥匙串中…", text: $llmAPIKey)
                                    .textFieldStyle(.roundedBorder)
                                    .font(AearFont.mono)

                                Button(llmKeySaved ? "已保存" : "保存 Key") {
                                    let trimmed = llmAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
                                    Task.detached(priority: .utility) {
                                        if trimmed.isEmpty {
                                            KeychainSecret.delete(account: LLMClient.keychainAccount)
                                        } else {
                                            KeychainSecret.save(trimmed, account: LLMClient.keychainAccount)
                                        }
                                        await MainActor.run {
                                            transcript.refreshLLMReadiness()
                                            copilot.refreshLLMConfiguration()
                                        }
                                    }
                                    llmKeySaved = true
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { llmKeySaved = false }
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(AearTheme.cerulean)
                            }
                        } else {
                            Text("当前为本机 Ollama 模式，无需 API Key；请确保本地 `ollama serve` 已启动。")
                                .font(AearFont.meta)
                                .foregroundStyle(AearTheme.cerulean)
                        }

                        HStack(spacing: 10) {
                            Button {
                                let trimmed = llmAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
                                if !trimmed.isEmpty {
                                    Task.detached(priority: .utility) {
                                        KeychainSecret.save(trimmed, account: LLMClient.keychainAccount)
                                        await MainActor.run {
                                            transcript.refreshLLMReadiness()
                                            copilot.refreshLLMConfiguration()
                                        }
                                    }
                                }
                                transcript.testLLMConnection(settings: controller.settings.llm, apiKey: trimmed)
                            } label: {
                                HStack(spacing: 6) {
                                    if transcript.isTestingLLM { ProgressView().controlSize(.small) }
                                    Text(transcript.isTestingLLM ? "测试中…" : "测试连接")
                                }
                            }
                            .buttonStyle(.bordered)
                            .disabled(transcript.isTestingLLM)

                            if let result = transcript.llmTestResult {
                                Label(result.message, systemImage: result.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                    .font(AearFont.meta)
                                    .foregroundStyle(result.ok ? Color(red: 0.16, green: 0.68, blue: 0.56) : .orange)
                                    .lineLimit(2)
                            }
                            Spacer()
                        }

                        Divider().opacity(0.4)

                        DisclosureGroup("自动化策略", isExpanded: $showLLMAutomation) {
                            VStack(alignment: .leading, spacing: 10) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Toggle("情景结束后自动生成 AI 纪要与待办", isOn: setting(\.llm.autoSummarizeConversations))
                                        .font(AearFont.callout)
                                        .toggleStyle(.switch)
                                    Text("通话挂断、日历会议结束或对话安静 5 分钟后自动总结 1 次，自动过滤零碎闲聊，不重复消耗 Token。")
                                        .font(AearFont.meta)
                                        .foregroundStyle(.secondary)
                                }

                                Toggle("自动用 AI 校对重叠录音的转写", isOn: setting(\.llm.autoOptimizeOverlaps))
                                    .font(AearFont.callout)
                                    .toggleStyle(.switch)
                            }
                            .padding(.top, 8)
                        }
                        .font(AearFont.metaMedium)
                        .foregroundStyle(.secondary)

                        DisclosureGroup("高级请求参数", isExpanded: $showLLMRequestAdvanced) {
                            VStack(alignment: .leading, spacing: 10) {
                                LabeledContent("温度覆盖") {
                                    TextField("默认", text: $llmTemperatureText)
                                        .textFieldStyle(.roundedBorder)
                                        .frame(width: 90)
                                    Text("0–2，留空用场景默认")
                                        .font(AearFont.meta)
                                        .foregroundStyle(.secondary)
                                }
                                .font(AearFont.callout)
                                .onChange(of: controller.settings.llm.temperatureOverride, initial: true) { _, newValue in
                                    let formatted = newValue.map { "\($0)" } ?? ""
                                    let trimmed = llmTemperatureText.trimmingCharacters(in: .whitespacesAndNewlines)
                                    let currentParsed = Double(trimmed)
                                    if newValue == nil {
                                        if !trimmed.isEmpty && currentParsed != nil && (0...2).contains(currentParsed!) {
                                            llmTemperatureText = ""
                                        }
                                    } else if currentParsed != newValue {
                                        llmTemperatureText = formatted
                                    }
                                }
                                .onChange(of: llmTemperatureText) { _, newValue in
                                    let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                                    if trimmed.isEmpty {
                                        if controller.settings.llm.temperatureOverride != nil {
                                            controller.updateSettings { $0.llm.temperatureOverride = nil }
                                        }
                                    } else if let value = Double(trimmed), (0...2).contains(value) {
                                        if controller.settings.llm.temperatureOverride != value {
                                            controller.updateSettings { $0.llm.temperatureOverride = value }
                                        }
                                    }
                                }

                                TokenLimitField("全局 Max Tokens", value: setting(\.llm.maxTokensOverride), placeholder: "场景默认")
                                TokenLimitField("纪要与纠错", value: setting(\.llm.summaryMaxTokensOverride))
                                TokenLimitField("副驾与轻任务", value: setting(\.llm.lightMaxTokensOverride))
                                Text("分组留空时沿用全局上限。纪要包含分段、汇总与会前备战，轻任务包含翻译、摘要压缩、测试连接和 Agent。额外请求体中的 max_tokens 优先级最高。")
                                    .font(AearFont.meta)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)

                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 12) {
                                        Text("额外请求体（JSON 对象）")
                                            .font(AearFont.callout)
                                        Spacer()
                                        Button("填入关思考示例") {
                                            controller.updateSettings { $0.llm.extraBodyJSON = #"{"reasoning_effort":"none"}"# }
                                        }
                                        .font(AearFont.meta)
                                        .buttonStyle(.borderless)
                                        Button("清空") {
                                            controller.updateSettings { $0.llm.extraBodyJSON = "" }
                                        }
                                        .font(AearFont.meta)
                                        .buttonStyle(.borderless)
                                        .disabled(controller.settings.llm.extraBodyJSON.isEmpty)
                                    }
                                    TextField("留空不附加额外请求参数", text: setting(\.llm.extraBodyJSON), axis: .vertical)
                                        .textFieldStyle(.roundedBorder)
                                        .font(AearFont.mono)
                                        .lineLimit(1...4)
                                }

                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 12) {
                                        Text("额外请求头（JSON 对象，值为字符串）")
                                            .font(AearFont.callout)
                                        Spacer()
                                        Button("清空") {
                                            controller.updateSettings { $0.llm.extraHeadersJSON = "" }
                                        }
                                        .font(AearFont.meta)
                                        .buttonStyle(.borderless)
                                        .disabled(controller.settings.llm.extraHeadersJSON.isEmpty)
                                    }
                                    TextField("留空不附加额外请求头", text: setting(\.llm.extraHeadersJSON), axis: .vertical)
                                        .textFieldStyle(.roundedBorder)
                                        .font(AearFont.mono)
                                        .lineLimit(1...3)
                                }

                                if let hint = llmRequestOverridesHint {
                                    Label(hint, systemImage: "exclamationmark.triangle.fill")
                                        .font(AearFont.meta)
                                        .foregroundStyle(.orange)
                                }

                                Text("示例：额外请求体如 {\"reasoning_effort\":\"none\"}（关思考）或 {\"chat_template_kwargs\":{\"thinking\":false}}；额外请求头如 {\"X-Custom-Header\":\"value\"}。所有模型请求均携带这些配置，额外请求体中的同名键覆盖内置值（如 temperature、max_tokens）。")
                                    .font(AearFont.meta)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(.top, 8)
                        }
                        .font(AearFont.metaMedium)
                        .foregroundStyle(.secondary)
                    }
                    .padding(14)
                    .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
            }
        }
    }

    private var copilotCard: some View {
        let systemAliasHint = SelfMentionDetector.systemDefaultAliases().joined(separator: ", ")
        let aliasPlaceholder = systemAliasHint.isEmpty
            ? "例如：建明, 武建明, Four"
            : "默认已识别：\(systemAliasHint)（可补充花名，逗号分隔）"

        return GlassCard(cornerRadius: 16, padding: 20) {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    cardTitle("耳返副驾", symbol: "headphones")
                    Spacer()
                }

                Toggle("启用实时副驾", isOn: setting(\.copilotEnabled))
                Text("实时提词和翻译会使用已启用的 AI 模型。选择远程模型时，相关发言和检索到的资料会发送给该服务。")
                    .font(AearFont.meta)
                    .foregroundStyle(.secondary)
                Toggle("自动提词", isOn: setting(\.autoPromptEnabled))
                    .disabled(!controller.settings.copilotEnabled)
                Toggle("自动翻译", isOn: Binding(
                    get: { controller.settings.translatesPeerSpeech },
                    set: copilot.setAutoTranslateEnabled
                ))
                .disabled(!controller.settings.copilotEnabled)
                Text("自动提词会根据对话核对资料、建议回复。自动翻译会在对方的英语原话下显示中文。两项都能在浮窗中单独暂停。")
                    .font(AearFont.meta)
                    .foregroundStyle(.secondary)
                Toggle("通话自动弹出防投屏耳返窗", isOn: setting(\.copilotAutoPopupInCall))
                    .disabled(!controller.settings.copilotEnabled)
                LabeledContent("我的名字 / 花名（被点名提醒）") {
                    TextField(aliasPlaceholder, text: setting(\.userNameAliases))
                }
                LabeledContent("我的默认角色和底牌") {
                    TextField("例如，我负责交付，排期需要团队确认", text: setting(\.userRoleBrief), axis: .vertical)
                        .lineLimit(2...4)
                }
                LabeledContent("会议窗口发言人识别（辅助功能）") {
                    if accessibilityTrusted {
                        TahoeTagPill(text: "辅助功能：已授权", style: .green, showDot: true)
                    } else {
                        Button("授权辅助功能") { MeetingWindowInspector.promptAccessibilityPermission() }
                    }
                }
                .onAppear { accessibilityTrusted = MeetingWindowInspector.isAccessibilityTrusted() }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    accessibilityTrusted = MeetingWindowInspector.isAccessibilityTrusted()
                }

                Divider().opacity(0.4)

                DisclosureGroup("更多副驾选项", isExpanded: $showCopilotAdvanced) {
                    VStack(alignment: .leading, spacing: 12) {
                        Picker("默认对方语言模式", selection: Binding(
                            get: { controller.settings.peerLanguageMode }, set: copilot.setPeerLanguageMode
                        )) {
                            ForEach(PeerLanguageMode.allCases, id: \.self) { mode in
                                Text(mode.displayName).tag(mode)
                            }
                        }
                        Toggle("自动学习参会人声纹", isOn: setting(\.autoLearnMeetingVoiceprints))
                        LabeledContent("实时副驾极速模型") {
                            TextField("可选，留空使用主模型", text: setting(\.llm.copilotModel))
                        }
                        Text("选择中文会议会关闭自动翻译，选择英语同传或中英双语会开启自动翻译。开启自动学习后，会将发言明确的参会人声纹保存在本机。")
                            .font(AearFont.meta)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.top, 8)
                }
                .font(AearFont.metaMedium)
                .foregroundStyle(.secondary)
            }
            .toggleStyle(.switch)
            .textFieldStyle(.roundedBorder)
        }
    }

    private var llmPresetBinding: Binding<LLMPreset> {
        Binding(
            get: { controller.settings.llm.preset },
            set: { newPreset in
                controller.updateSettings {
                    $0.llm.applyPreset(newPreset)
                }
            }
        )
    }

    private struct TokenLimitField: View {
        let title: String
        @Binding var value: Int?
        let placeholder: String
        @State private var text = ""

        init(_ title: String, value: Binding<Int?>, placeholder: String = "沿用全局") {
            self.title = title
            self._value = value
            self.placeholder = placeholder
        }

        var body: some View {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let invalid = !trimmed.isEmpty && (Int(trimmed) ?? 0) <= 0
            LabeledContent(title) {
                if invalid {
                    Text("请填正整数，当前输入未保存")
                        .font(AearFont.meta)
                        .foregroundStyle(.orange)
                }
                TextField(placeholder, text: $text)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 100)
            }
            .font(AearFont.callout)
            .onChange(of: value, initial: true) { _, newValue in
                text = newValue.map(String.init) ?? ""
            }
            .onChange(of: text) { _, newText in
                let raw = newText.trimmingCharacters(in: .whitespacesAndNewlines)
                let parsed = Int(raw)
                guard raw.isEmpty || (parsed ?? 0) > 0, parsed != value else { return }
                value = parsed
            }
        }
    }

    private var llmRequestOverridesHint: String? {
        let temp = llmTemperatureText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !temp.isEmpty {
            guard let value = Double(temp), (0...2).contains(value) else {
                return "温度覆盖需为 0 到 2 之间的数字，留空则使用默认温度。"
            }
        }
        return controller.settings.llm.requestOverridesError
    }

    private var recordingCard: some View {
        GlassCard(cornerRadius: 16, padding: 20) {
            VStack(alignment: .leading, spacing: 16) {
                cardTitle("录音与收音设备", symbol: "mic.fill")

                VStack(alignment: .leading, spacing: 8) {
                    Text("录音模式")
                        .font(AearFont.bodyMedium)
                    HStack(spacing: 10) {
                        ForEach(RecordingMode.allCases, id: \.self) { mode in
                            let selected = controller.settings.recordingMode == mode
                            Button {
                                controller.setRecordingMode(mode)
                            } label: {
                                VStack(alignment: .leading, spacing: 5) {
                                    HStack(spacing: 6) {
                                        Image(systemName: mode == .continuous ? "waveform" : "phone.badge.waveform")
                                            .font(.system(size: 13, weight: .semibold))
                                            .foregroundStyle(selected ? AearTheme.cerulean : .secondary)
                                        Text(mode.displayName)
                                            .font(AearFont.calloutMedium)
                                            .foregroundStyle(.primary)
                                        Spacer()
                                        if selected {
                                            Image(systemName: "checkmark.circle.fill")
                                                .font(.system(size: 13))
                                                .foregroundStyle(AearTheme.cerulean)
                                        }
                                    }
                                    Text(mode.subtitle)
                                        .font(AearFont.meta)
                                        .foregroundStyle(.secondary)
                                        .multilineTextAlignment(.leading)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                .padding(12)
                                .frame(maxWidth: .infinity, minHeight: 84, alignment: .topLeading)
                                .background(
                                    selected ? AearTheme.ceruleanSoft.opacity(0.65) : Color.primary.opacity(0.035),
                                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .strokeBorder(selected ? AearTheme.cerulean : AearTheme.glassBorder, lineWidth: selected ? 1.4 : 1)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                Divider().opacity(0.45)

                Toggle("登录 Mac 时自动启动耳返", isOn: setting(\.startAtLogin))
                    .font(AearFont.body)
                    .toggleStyle(.switch)

                Toggle(controller.settings.recordingMode == .meetingsOnly ? "启动后自动进入通话监听状态" : "启动后自动开始录音", isOn: setting(\.startRecordingAtLaunch))
                    .font(AearFont.body)
                    .toggleStyle(.switch)

                Divider().opacity(0.45)

                VStack(alignment: .leading, spacing: 10) {
                    if controller.settings.recordingMode == .meetingsOnly {
                        Text("当前为「仅通话/开会时自动录」模式，全天候按需自动触发，无需设置定时排班。")
                            .font(AearFont.meta)
                            .foregroundStyle(.secondary)
                    } else {
                        Toggle("定时自动开启 / 暂停录音", isOn: Binding(
                            get: { controller.settings.recordingSchedule.enabled },
                            set: { val in
                                controller.updateSettings { $0.recordingSchedule.enabled = val }
                            }
                        ))
                        .font(AearFont.body)
                        .toggleStyle(.switch)

                        if controller.settings.recordingSchedule.enabled {
                            VStack(alignment: .leading, spacing: 10) {
                                HStack(spacing: 8) {
                                    Text("生效日期")
                                        .font(AearFont.meta)
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Button("工作日") {
                                        controller.updateSettings { $0.recordingSchedule.weekdays = RecordingSchedule.workdays }
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    Button("每天") {
                                        controller.updateSettings { $0.recordingSchedule.weekdays = RecordingSchedule.everyDay }
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }

                                HStack(spacing: 6) {
                                    ForEach([(2, "一"), (3, "二"), (4, "三"), (5, "四"), (6, "五"), (7, "六"), (1, "日")], id: \.0) { dayNum, label in
                                        let selected = controller.settings.recordingSchedule.weekdays.contains(dayNum)
                                        Button {
                                            controller.updateSettings { settings in
                                                if settings.recordingSchedule.weekdays.contains(dayNum) {
                                                    if settings.recordingSchedule.weekdays.count > 1 {
                                                        settings.recordingSchedule.weekdays.remove(dayNum)
                                                    }
                                                } else {
                                                    settings.recordingSchedule.weekdays.insert(dayNum)
                                                }
                                            }
                                        } label: {
                                            Text(label)
                                                .font(.system(size: 12.5, weight: .semibold))
                                                .foregroundStyle(selected ? Color.white : Color.primary)
                                                .frame(width: 32, height: 28)
                                                .background(
                                                    selected ? AnyShapeStyle(AearTheme.cerulean) : AnyShapeStyle(Color.primary.opacity(0.07)),
                                                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                                                )
                                        }
                                        .buttonStyle(.plain)
                                    }
                                    Spacer()
                                }

                                HStack(spacing: 12) {
                                    HStack(spacing: 6) {
                                        Text("开始")
                                            .font(AearFont.meta)
                                            .foregroundStyle(.secondary)
                                        DatePicker("", selection: scheduleTimeBinding(\.startMinutes), displayedComponents: .hourAndMinute)
                                            .labelsHidden()
                                            .datePickerStyle(.compact)
                                            .frame(width: 86)
                                    }
                                    Text("至")
                                        .font(AearFont.meta)
                                        .foregroundStyle(.secondary)
                                    HStack(spacing: 6) {
                                        Text("结束")
                                            .font(AearFont.meta)
                                            .foregroundStyle(.secondary)
                                        DatePicker("", selection: scheduleTimeBinding(\.endMinutes), displayedComponents: .hourAndMinute)
                                            .labelsHidden()
                                            .datePickerStyle(.compact)
                                            .frame(width: 86)
                                    }
                                    Spacer()
                                    Text(controller.settings.recordingSchedule.summaryText)
                                        .font(AearFont.meta)
                                        .foregroundStyle(AearTheme.cerulean)
                                }

                                Text("到点自动开录、结束自动暂停；非计划时段你仍可随时手动开启，本轮不会被强行打断。")
                                    .font(AearFont.meta)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(12)
                            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        } else {
                            Text("关闭时将全天持续录音；开启后可设为「工作日 09:00 – 20:00」等定时段。")
                                .font(AearFont.meta)
                                .foregroundStyle(.secondary)
                        }

                        Divider().opacity(0.35)

                        Toggle("锁屏且环境安静 2 分钟后自动暂停录音（解锁即恢复）", isOn: setting(\.pauseOnScreenLock))
                            .font(AearFont.body)
                            .toggleStyle(.switch)
                        Text("离开工位锁屏后省电并避免空录；若锁屏时你仍在桌边当面交谈或正在通话中，不会中断录音。")
                            .font(AearFont.meta)
                            .foregroundStyle(.secondary)
                    }
                }

                Divider().opacity(0.45)

                HotkeyRecorderRow(controller: controller)

                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("收音设备")
                                .font(AearFont.body)
                            Text("默认自动检测当前通话麦克风，也可独立指定设备，不改电脑系统默认")
                                .font(AearFont.meta)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("自动检测") {
                            controller.autoDetectAudioDevices()
                        }
                        .font(AearFont.metaMedium)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("自动检测麦克风与外放，并修复无线麦占用扬声器问题")

                        InputDeviceMenu(controller: controller) {
                            HStack(spacing: 8) {
                                Image(systemName: "mic.fill")
                                    .font(.system(size: 13))
                                    .foregroundStyle(AearTheme.cerulean)
                                Text(controller.selectedInputLabel)
                                    .font(AearFont.calloutMedium)
                                    .lineLimit(1)
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(AearTheme.glassBorder, lineWidth: 1))
                        }
                    }

                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("外放 / 扬声器设备")
                                .font(AearFont.body)
                            Text("自动检测电脑播放输出；若无线领夹麦误占系统外放，会自动切回扬声器")
                                .font(AearFont.meta)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Menu {
                            let realOutputs = controller.outputDevices.filter { !$0.isVirtual && !$0.isWirelessMicReceiver }
                            let shownOutputs = realOutputs.isEmpty ? controller.outputDevices.filter { !$0.isVirtual } : realOutputs
                            ForEach(shownOutputs) { out in
                                Button {
                                    controller.selectOutputDevice(out)
                                } label: {
                                    let title = "\(out.name)（\(out.transport)）"
                                    if out.isDefault {
                                        SwiftUI.Label(title, systemImage: "checkmark")
                                    } else {
                                        Text(title)
                                    }
                                }
                            }
                            Divider()
                            Button("刷新设备列表") { controller.refreshInputDevices() }
                            Button("打开系统声音设置…") { controller.openSystemSoundSettings() }
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "speaker.wave.2.fill")
                                    .font(.system(size: 13))
                                    .foregroundStyle(AearTheme.cerulean)
                                Text(controller.displayedOutputName)
                                    .font(AearFont.calloutMedium)
                                    .lineLimit(1)
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(AearTheme.glassBorder, lineWidth: 1))
                        }
                        .menuStyle(.borderlessButton)
                    }

                    if controller.isUsingFallbackInput {
                        HStack(spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                            Text("已选设备「\(controller.settings.inputDeviceName ?? "指定麦克风")」当前未连接，正临时使用「\(controller.deviceName)」，重新连上后自动切回。")
                                .font(AearFont.meta)
                                .foregroundStyle(.orange)
                        }
                    }

                    // Real-time input level test bar isolated into its own leaf view.
                    SettingsInputMeterSection(
                        meter: controller.meter,
                        isRecording: controller.status == .recording,
                        deviceName: controller.deviceName
                    )

                    Divider().opacity(0.45)

                    HStack(alignment: .center, spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("同时录制电脑系统声音（双轨分声道）")
                                .font(AearFont.body)
                            Text("戴耳机开会也能录到对方声音。左声道录麦克风（自动标「我」）、右声道录系统音（自动标「对方」），双方同时说话不串音。")
                                .font(AearFont.meta)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Picker("", selection: Binding(
                            get: { controller.settings.systemAudioMode },
                            set: { controller.setSystemAudioMode($0) }
                        )) {
                            ForEach(SystemAudioMode.allCases, id: \.self) { mode in
                                Text(mode.displayName).tag(mode)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 155)
                    }

                    if controller.settings.systemAudioMode != .off {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 8) {
                                if let error = controller.systemAudioError {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .foregroundStyle(.orange)
                                    Text(error)
                                        .font(AearFont.meta)
                                        .foregroundStyle(.orange)
                                } else if controller.isSystemAudioActive {
                                    Circle()
                                        .fill(AearTheme.cerulean)
                                        .frame(width: 7, height: 7)
                                    if let meeting = controller.activeMeeting {
                                        Text("检测到正在「\(meeting.app.displayName)」中 · 已自动混录对方声音")
                                            .font(AearFont.meta)
                                            .foregroundStyle(AearTheme.cerulean)
                                    } else {
                                        Text("正在混录电脑系统声音（已自动排除音乐/视频播放器与系统提示音）")
                                            .font(AearFont.meta)
                                            .foregroundStyle(AearTheme.cerulean)
                                    }
                                } else if controller.settings.systemAudioMode == .autoInMeeting {
                                    Image(systemName: "waveform.badge.magnifyingglass")
                                        .font(.system(size: 12))
                                        .foregroundStyle(.secondary)
                                    Text("自动监测已开启 · 腾讯/飞书/微信语音/FaceTime 等通话时自动双轨录制")
                                        .font(AearFont.meta)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                            }

                            if controller.settings.systemAudioMode == .always {
                                HStack(alignment: .center, spacing: 10) {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .font(.system(size: 12))
                                        .foregroundStyle(.orange)
                                    Text("「始终开启」会把网页视频等电脑外放也持续录进「对方」声道；日常办公推荐用「通话/开会时自动开启」，闭麦听课/看直播可在菜单栏点「电脑声」。")
                                        .font(AearFont.meta)
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                    Spacer(minLength: 4)
                                    Button("切回仅通话开启") {
                                        controller.setSystemAudioMode(.autoInMeeting)
                                    }
                                    .font(AearFont.metaMedium)
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }
                                .padding(10)
                                .background(Color.orange.opacity(0.09), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Color.orange.opacity(0.28), lineWidth: 1))
                            }

                            HStack(spacing: 8) {
                                Button {
                                    controller.testAndAuthorizeSystemAudio()
                                } label: {
                                    HStack(spacing: 5) {
                                        if controller.isTestingSystemAudio {
                                            ProgressView().controlSize(.mini)
                                        }
                                        Text(controller.isTestingSystemAudio ? "正在检测…" : "授权 / 测试系统声音")
                                            .font(AearFont.metaMedium)
                                    }
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(AearTheme.cerulean)
                                .controlSize(.small)
                                .disabled(controller.isTestingSystemAudio)

                                Button("打开隐私设置") {
                                    controller.openSystemAudioPrivacySettings()
                                }
                                .font(AearFont.metaMedium)
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }

                            if let message = controller.systemAudioTestMessage {
                                Text(message)
                                    .font(AearFont.meta)
                                    .foregroundStyle(controller.systemAudioError == nil ? Color.secondary : Color.orange)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }

                    Divider().opacity(0.45)

                    HStack(alignment: .center, spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("日历会议自动关联")
                                .font(AearFont.body)
                            Text("纯本地读取 Mac 日历，自动给时间轴对话冠上会议标题，并将参会人置顶到说话人快捷菜单（不上云）。")
                                .font(AearFont.meta)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if transcript.calendarAuthorized {
                            HStack(spacing: 5) {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.system(size: 12))
                                Text("已关联")
                                    .font(AearFont.metaMedium)
                            }
                            .foregroundStyle(Color(red: 0.16, green: 0.68, blue: 0.56))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Color(red: 0.16, green: 0.68, blue: 0.56).opacity(0.14), in: Capsule())
                        } else {
                            Button("授权读取本地日历") {
                                transcript.requestCalendarAccess()
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Software Update Card

    private var softwareUpdateCard: some View {
        GlassCard(cornerRadius: 16, padding: 20) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .center, spacing: 12) {
                    cardTitle("软件更新", symbol: "arrow.down.circle.fill")
                    Text("v\(updater.currentVersion)")
                        .font(AearFont.mono)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.primary.opacity(0.06), in: Capsule())
                    Spacer()

                    Link(destination: updater.releasesPageURL) {
                        Label("GitHub Releases", systemImage: "arrow.up.right.square")
                            .font(AearFont.metaMedium)
                    }
                    .foregroundStyle(AearTheme.cerulean)

                    Button {
                        updater.checkNow()
                    } label: {
                        if case .checking = updater.state {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.small)
                                Text("检查中…")
                            }
                        } else {
                            Text("检查更新")
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .disabled(updater.isBusy)
                }

                switch updater.state {
                case .idle:
                    Text("通过 GitHub Releases（\(updater.repository)）检查并安装已公证新版。")
                        .font(AearFont.meta)
                        .foregroundStyle(.secondary)

                case .checking:
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在从 GitHub 查询最新发布版本…")
                            .font(AearFont.meta)
                            .foregroundStyle(.secondary)
                    }

                case .upToDate(let checkedAt):
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(Color(red: 0.16, green: 0.68, blue: 0.56))
                        Text("已是最新版本 · 上次检查 \(Self.clock.string(from: checkedAt))")
                            .font(AearFont.callout)
                            .foregroundStyle(.secondary)
                    }

                case .available(let release):
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 8) {
                            Text("发现新版本 v\(release.version.description)")
                                .font(AearFont.bodySemibold)
                                .foregroundStyle(AearTheme.cerulean)
                            if release.dmgByteCount > 0 {
                                Text("· \(ByteSize.string(release.dmgByteCount))")
                                    .font(AearFont.meta)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Link("前往下载页", destination: release.htmlURL)
                                .font(AearFont.metaMedium)
                                .foregroundStyle(.secondary)
                            Button {
                                updater.downloadAndInstall(release)
                            } label: {
                                Label("下载并更新", systemImage: "arrow.down.circle.fill")
                                    .font(AearFont.calloutMedium)
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .background(AearTheme.cerulean, in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }

                        if !release.notes.isEmpty {
                            ScrollView {
                                Text(release.notes)
                                    .font(AearFont.meta)
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .textSelection(.enabled)
                            }
                            .frame(maxHeight: 110)
                            .padding(10)
                            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                    }

                case .downloading(let release, let progress):
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("正在下载 \(release.dmgAssetName)…")
                                .font(AearFont.calloutMedium)
                            Spacer()
                            Text("\(Int((progress * 100).rounded()))%")
                                .font(AearFont.mono)
                                .foregroundStyle(AearTheme.cerulean)
                        }
                        ProgressView(value: progress)
                            .tint(AearTheme.cerulean)
                    }

                case .installing(let release, let step):
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在更新至 v\(release.version.description)：\(step)")
                            .font(AearFont.callout)
                            .foregroundStyle(.secondary)
                    }

                case .error(let message):
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(message)
                            .font(AearFont.meta)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    // MARK: - Storage Card

    private var storageCard: some View {
        GlassCard(cornerRadius: 16, padding: 20) {
            VStack(alignment: .leading, spacing: 14) {
                cardTitle("存储位置", symbol: "folder.fill")

                HStack {
                    Text("当前位置")
                        .font(AearFont.body)
                    Spacer()
                    Text(locationName)
                        .font(AearFont.bodyMedium)
                }

                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text("目录路径")
                        .font(AearFont.body)
                    Spacer()
                    Text(controller.currentStoragePath)
                        .font(AearFont.mono)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .lineLimit(2)
                        .multilineTextAlignment(.trailing)
                }

                switch controller.storageStatus.route {
                case .primary:
                    if let free = controller.storageStatus.primaryFreeBytes {
                        HStack {
                            Text("剩余可用空间")
                                .font(AearFont.body)
                            Spacer()
                            Text(ByteSize.string(free))
                                .font(AearFont.callout)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                    }
                case .staging:
                    Text("目标存储位置当前不可用，正暂存到本机：\(controller.storageStatus.primaryProblem ?? "")")
                        .font(AearFont.callout)
                        .foregroundStyle(.orange)
                case .paused(let reason):
                    Text("已暂停录音：\(reason)")
                        .font(AearFont.callout)
                        .foregroundStyle(.orange)
                }

                HStack(spacing: 10) {
                    Button("更改位置…") { controller.chooseStorageLocation() }
                        .font(AearFont.callout)
                        .disabled(controller.isMigrating)
                    Button("在访达中打开") { controller.revealStorageLocation() }
                        .font(AearFont.callout)
                    Button("恢复默认") { controller.useDefaultStorageLocation() }
                        .font(AearFont.callout)
                        .disabled(controller.settings.storageLocation == nil || controller.isMigrating)
                }
                .controlSize(.large)

                if controller.isMigrating {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在校验并迁移已有录音到新位置…")
                            .font(AearFont.callout)
                            .foregroundStyle(AearTheme.cerulean)
                    }
                } else if let migrationMsg = controller.migrationStatusMessage {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(AearTheme.cerulean)
                        Text(migrationMsg)
                            .font(AearFont.callout)
                            .foregroundStyle(.secondary)
                    }
                }

                Text("录音文件保存在这里，可选择本机任意文件夹或外置硬盘。转写文字和数据库始终留在应用数据目录；目标位置暂时不可用时会先暂存到本机，恢复后自动搬回。")
                    .font(AearFont.meta)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Retention & Transcription Card

    private var retentionAndTranscriptionCard: some View {
        GlassCard(cornerRadius: 16, padding: 20) {
            VStack(alignment: .leading, spacing: 14) {
                cardTitle("录音保留与本机转写", symbol: "clock.arrow.circlepath")

                HStack {
                    Text("录音音频保留周期")
                        .font(AearFont.body)
                    Spacer()
                    Picker("", selection: retention) {
                        ForEach(RetentionPolicy.presets, id: \.self) { days in
                            Text(RetentionPolicy(days: days).label()).tag(RetentionChoice.days(days))
                        }
                        Text("自定义…").tag(RetentionChoice.custom)
                    }
                    .labelsHidden()
                    .controlSize(.large)
                    .frame(width: 150)
                }

                if retention.wrappedValue == .custom {
                    Stepper("自定义保留 \(controller.settings.retention.days ?? 1) 天", value: customDays, in: 1...3650)
                        .font(AearFont.body)
                }

                Text("过了保留期仅清理音频文件，转写文字和时间戳永久保留。目标盘剩余空间低于 5 GB 时会提前清理最旧录音（保留最近 24 小时）。")
                    .font(AearFont.meta)
                    .foregroundStyle(.secondary)

                Divider().opacity(0.45)

                HStack {
                    Text("离线中文语音识别")
                        .font(AearFont.body)
                    Spacer()
                    switch transcript.readiness {
                    case .ready:
                        Label("已就绪", systemImage: "checkmark.circle.fill")
                            .font(AearFont.calloutMedium)
                            .foregroundStyle(AearTheme.cerulean)
                    case .checking:
                        Text("正在检查…")
                            .font(AearFont.callout)
                            .foregroundStyle(.secondary)
                    case .missingModel:
                        Button("下载中文语言包") { transcript.installModel() }
                            .controlSize(.large)
                    case .installing(let progress):
                        ProgressView(value: progress).frame(width: 140)
                    case .notAllowed:
                        Button("前往系统设置授权") { ReadinessBanner.openSpeechSettings() }
                            .controlSize(.large)
                    case .unavailable(let reason):
                        Text(reason).font(AearFont.meta).foregroundStyle(.orange)
                    }
                }

                DisclosureGroup("静音空间优化（默认已自动清理无声录音块）", isExpanded: $showSilentAudioAdvanced) {
                    VStack(alignment: .leading, spacing: 10) {
                        Toggle("转写后自动删除没有语音的录音块（推荐开启）", isOn: setting(\.deleteSilentAudio))
                            .font(AearFont.body)
                            .toggleStyle(.switch)

                        HStack(spacing: 10) {
                            Text(controller.silentCleanupMessage ?? "可手动清理之前保留的无声历史音频以释放空间")
                                .font(AearFont.meta)
                                .foregroundStyle(controller.silentCleanupMessage != nil ? AearTheme.cerulean : .secondary)
                            Spacer()
                            Button("清理历史静音块") {
                                controller.cleanExistingSilentAudio()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                    .padding(.top, 8)
                }
                .font(AearFont.metaMedium)
                .foregroundStyle(.secondary)

                if transcript.failed > 0 {
                    HStack {
                        Text("\(transcript.failed) 块录音转写失败")
                            .font(AearFont.callout)
                            .foregroundStyle(.orange)
                        Spacer()
                        Button("全部重试") { transcript.retryFailed() }
                            .controlSize(.large)
                    }
                }
            }
        }
    }

    // MARK: - Speakers Card

    private var speakersCard: some View {
        GlassCard(cornerRadius: 16, padding: 20) {
            VStack(alignment: .leading, spacing: 16) {
                cardTitle("说话人区分与声纹识别", symbol: "person.2.wave.2.fill")

                // 1. Engine Selector
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("区分方式")
                            .font(AearFont.body)
                        Spacer()
                        segmentedPills(
                            options: [
                                (SpeakerDiarizationProvider.off, "关闭"),
                                (SpeakerDiarizationProvider.localModel, "本机小模型"),
                                (SpeakerDiarizationProvider.onlineAPI, "在线 API"),
                            ],
                            selection: diarizationProvider
                        )
                    }
                    Text(providerSummary)
                        .font(AearFont.meta)
                        .foregroundStyle(.secondary)
                }

                // 2. Provider-specific configuration panel
                switch controller.settings.diarization.provider {
                case .off:
                    EmptyView()
                case .localModel:
                    localModelPanel
                case .onlineAPI:
                    onlineAPIPanel
                }

                Divider().opacity(0.45)

                // 3. Dedicated "My Voice" enrollment block
                myVoicePanel

                Divider().opacity(0.45)

                // 4. Speaker directory + per-speaker enrollment + relink all
                VStack(alignment: .leading, spacing: 10) {
                    Text("常见说话人名单")
                        .font(AearFont.bodySemibold)

                    HStack(spacing: 10) {
                        TextField("添加常见说话人（例如：产品经理、老张）", text: $newSpeakerName)
                            .textFieldStyle(.roundedBorder)
                            .font(AearFont.callout)
                            .controlSize(.large)
                            .onSubmit(addSpeakerAction)
                        Button("添加", action: addSpeakerAction)
                            .controlSize(.large)
                            .disabled(newSpeakerName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    if transcript.speakers.isEmpty {
                        Text("暂未添加说话人。可先录制「我的声音」，或在时间轴右键任意句子直接标记。")
                            .font(AearFont.meta)
                            .foregroundStyle(.secondary)
                    } else {
                        FlowSpeakerList(
                            speakers: transcript.speakers,
                            sampleCounts: transcript.speakerSampleCounts,
                            onEnroll: { speaker in enrollingSpeaker = speaker },
                            onDelete: { transcript.deleteSpeaker($0) }
                        )
                    }
                }

                Divider().opacity(0.45)

                HStack(spacing: 12) {
                    Button {
                        transcript.relinkAllSpeakersNow()
                    } label: {
                        HStack(spacing: 6) {
                            if transcript.isRelinking {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "sparkles")
                            }
                            Text(transcript.isRelinking ? "正在识别…" : "重新识别全部录音")
                        }
                        .font(AearFont.calloutMedium)
                    }
                    .controlSize(.large)
                    .disabled(transcript.isRelinking || controller.settings.diarization.provider == .off)

                    if let status = transcript.relinkStatusMessage {
                        Text(status)
                            .font(AearFont.meta)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
            }
        }
    }

    private var senseVoiceCard: some View {
        GlassCard(cornerRadius: 16, padding: 20) {
            VStack(alignment: .leading, spacing: 14) {
                cardTitle("本机高精度语音识别（SenseVoice Small）", symbol: "waveform")
                Picker("识别引擎", selection: setting(\.asrBackend)) {
                    ForEach(LocalASRBackend.allCases, id: \.self) { backend in
                        Text(backend.displayName).tag(backend)
                    }
                }
                Text("SenseVoice 支持离线中英混识。模型未就绪时，使用 macOS 系统语音识别。")
                    .font(AearFont.meta)
                    .foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    switch transcript.senseVoiceModelStatus {
                    case .notDownloaded:
                        Text("未下载").foregroundStyle(.secondary)
                        Spacer()
                        senseVoiceDownloadButton
                    case .downloading(let progress):
                        ProgressView(value: progress)
                        Text("下载中 \(Int(progress * 100))%").monospacedDigit()
                    case .ready(let bytes):
                        Label("已就绪 · \(ByteSize.string(bytes))", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(AearTheme.cerulean)
                        Spacer()
                        clearSenseVoiceButton
                    case .failed(let reason):
                        Text(reason).foregroundStyle(.orange).textSelection(.enabled)
                        Spacer()
                        senseVoiceDownloadButton
                        clearSenseVoiceButton
                    }
                }
                .font(AearFont.calloutMedium)
                .controlSize(.small)
            }
        }
    }

    private var senseVoiceDownloadButton: some View {
        Button {
            if controller.settings.asrBackend != .autoSenseVoice {
                controller.updateSettings { $0.asrBackend = .autoSenseVoice }
            }
            transcript.downloadSenseVoiceModel()
        } label: {
            Label("下载并启用（推荐）", systemImage: "arrow.down.circle")
        }
        .buttonStyle(.borderedProminent)
    }

    private var clearSenseVoiceButton: some View {
        Button("清理模型缓存") { transcript.deleteSenseVoiceModel() }
    }

    private var localModelPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("CAM++ 中文声纹小模型（CoreML · ANE 加速）")
                        .font(AearFont.bodyMedium)
                    Text("3D-Speaker 开源中文声纹模型，下载一次后完全本机离线运行，零费用。")
                        .font(AearFont.meta)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                switch transcript.voiceprintModelStatus {
                case .notDownloaded:
                    Button {
                        transcript.downloadVoiceprintModel()
                    } label: {
                        Label("下载模型 (28 MB)", systemImage: "arrow.down.circle")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(AearTheme.cerulean)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(AearTheme.ceruleanSoft, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(AearTheme.cerulean.opacity(0.25), lineWidth: 0.8)
                            )
                    }
                    .buttonStyle(.plain)

                case .downloading:
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在下载并编译模型…")
                            .font(AearFont.callout)
                            .foregroundStyle(AearTheme.cerulean)
                    }

                case .ready(let bytes):
                    HStack(spacing: 10) {
                        Label("已就绪 · \(ByteSize.string(bytes))", systemImage: "checkmark.circle.fill")
                            .font(AearFont.calloutMedium)
                            .foregroundStyle(AearTheme.cerulean)
                        Button("删除缓存") {
                            transcript.deleteVoiceprintModel()
                        }
                        .font(AearFont.meta)
                        .controlSize(.small)
                    }

                case .failed(let reason):
                    VStack(alignment: .trailing, spacing: 4) {
                        Button("重试下载") { transcript.downloadVoiceprintModel() }
                            .controlSize(.small)
                        Text(reason)
                            .font(AearFont.meta)
                            .foregroundStyle(.orange)
                            .lineLimit(2)
                    }
                }
            }

            HStack {
                Text("声纹匹配灵敏度")
                    .font(AearFont.body)
                Spacer()
                segmentedPills(
                    options: SpeakerSensitivity.allCases.map { ($0, $0.label) },
                    selection: diarizationSensitivity
                )
            }
        }
        .padding(14)
        .background(Color.primary.opacity(0.025), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.8))
    }

    private var onlineAPIPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("服务商协议")
                    .font(AearFont.body)
                Spacer()
                Picker("", selection: onlinePreset) {
                    ForEach(OnlineDiarizationPreset.allCases, id: \.self) { preset in
                        Text(preset.label).tag(preset)
                    }
                }
                .labelsHidden()
                .controlSize(.large)
                .frame(width: 200)
            }

            HStack(spacing: 10) {
                Text("Base URL")
                    .font(AearFont.callout)
                    .frame(width: 82, alignment: .leading)
                TextField("https://api.openai.com/v1", text: setting(\.diarization.onlineBaseURL))
                    .textFieldStyle(.roundedBorder)
                    .font(AearFont.mono)
            }

            HStack(spacing: 10) {
                Text("模型名称")
                    .font(AearFont.callout)
                    .frame(width: 82, alignment: .leading)
                TextField("gpt-4o-transcribe-diarize", text: setting(\.diarization.onlineModel))
                    .textFieldStyle(.roundedBorder)
                    .font(AearFont.mono)
            }

            HStack(spacing: 10) {
                Text("API Key")
                    .font(AearFont.callout)
                    .frame(width: 82, alignment: .leading)
                SecureField("输入密钥（安全保存在 macOS 钥匙串）", text: $onlineAPIKey)
                    .textFieldStyle(.roundedBorder)
                    .font(AearFont.mono)
                Button(apiKeySaved ? "已保存" : "保存密钥") {
                    KeychainSecret.save(onlineAPIKey, account: OnlineDiarizer.keychainAccount)
                    apiKeySaved = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { apiKeySaved = false }
                }
                .controlSize(.large)
            }

            Toggle("用在线返回的高精度文字覆盖本机转写", isOn: setting(\.diarization.onlineReplaceText))
                .font(AearFont.callout)
                .toggleStyle(.switch)

            HStack(spacing: 10) {
                Button {
                    KeychainSecret.save(onlineAPIKey, account: OnlineDiarizer.keychainAccount)
                    transcript.testOnlineDiarization(apiKey: onlineAPIKey)
                } label: {
                    HStack(spacing: 6) {
                        if transcript.isTestingOnlineAPI {
                            ProgressView().controlSize(.small)
                        }
                        Text(transcript.isTestingOnlineAPI ? "测试中…" : "测试连接")
                    }
                }
                .controlSize(.large)
                .disabled(transcript.isTestingOnlineAPI || onlineAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                if let result = transcript.onlineTestResult {
                    Text(result.message)
                        .font(AearFont.meta)
                        .foregroundStyle(result.ok ? AearTheme.cerulean : .orange)
                }
                Spacer()
            }

            Text("开启在线模式后，新录完的音频块会单次直传至上述接口获取说话人标签；API Key 仅保存在本机钥匙串，不写入数据库。")
                .font(AearFont.meta)
                .foregroundStyle(.secondary)
        }
        .padding(14)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var myVoicePanel: some View {
        let selfSpeaker = transcript.speakers.first(where: { $0.isSelf })
        let counts = selfSpeaker.flatMap { transcript.speakerSampleCounts[$0.id] } ?? (0, 0)
        let totalSamples = counts.enrolled + counts.labelled

        return HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    SpeakerPill(speakerID: "spk_self", label: selfSpeaker?.name ?? "我")
                    Text("我的声音识别")
                        .font(AearFont.bodySemibold)
                }
                if totalSamples > 0 {
                    Text("已学习 \(totalSamples) 段声音特征（直接录入 \(counts.enrolled) 段，时间轴标注 \(counts.labelled) 句），新录音会自动区分「我」和他人。")
                        .font(AearFont.meta)
                        .foregroundStyle(.secondary)
                } else {
                    Text("录 8 秒自然说话声，让耳返记住你的声纹，之后自动标出哪些话是你说的。")
                        .font(AearFont.meta)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            HStack(spacing: 8) {
                Button {
                    let me = transcript.ensureSelfSpeaker()
                    enrollingSpeaker = me
                } label: {
                    Label(counts.enrolled > 0 ? "补充 / 重录声纹" : "录制我的声音 (8 秒)", systemImage: "mic.badge.plus")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(AearTheme.cerulean)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(AearTheme.ceruleanSoft, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(AearTheme.cerulean.opacity(0.25), lineWidth: 0.8)
                        )
                }
                .buttonStyle(.plain)

                if let me = selfSpeaker, counts.enrolled > 0 {
                    Button("清除") {
                        transcript.clearEnrollments(for: me)
                    }
                    .font(AearFont.callout)
                    .controlSize(.large)
                }
            }
        }
        .padding(14)
        .background(AearTheme.ceruleanSoft.opacity(0.45), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var providerSummary: String {
        switch controller.settings.diarization.provider {
        case .off:
            return "已关闭自动区分；仍可在时间轴右键任意句子手动标记说话人。"
        case .localModel:
            return "使用本机 CAM++ 轻量声纹小模型离线比对声纹，自动区分「我」与常见联系人，数据不离开电脑。"
        case .onlineAPI:
            return "调用你配置的在线语音接口对每个录音块区分说话人，适合多人快速插话和远场会议。"
        }
    }

    private var diarizationProvider: Binding<SpeakerDiarizationProvider> {
        Binding(
            get: { controller.settings.diarization.provider },
            set: { value in controller.updateSettings { $0.diarization.provider = value } }
        )
    }

    private var diarizationSensitivity: Binding<SpeakerSensitivity> {
        Binding(
            get: { controller.settings.diarization.sensitivity },
            set: { value in controller.updateSettings { $0.diarization.sensitivity = value } }
        )
    }

    private var onlinePreset: Binding<OnlineDiarizationPreset> {
        Binding(
            get: { controller.settings.diarization.onlinePreset },
            set: { preset in
                controller.updateSettings {
                    $0.diarization.onlinePreset = preset
                    $0.diarization.onlineBaseURL = preset.defaultBaseURL
                    $0.diarization.onlineModel = preset.defaultModel
                }
            }
        )
    }

    // MARK: - Diagnostics / Events Card

    private var eventsCard: some View {
        GlassCard(cornerRadius: 16, padding: 20) {
            VStack(alignment: .leading, spacing: 12) {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { showEvents.toggle() }
                } label: {
                    HStack {
                        cardTitle("运行诊断与最近事件", symbol: "list.bullet.rectangle")
                        Spacer()
                        Image(systemName: showEvents ? "chevron.up" : "chevron.down")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if showEvents {
                    Divider().opacity(0.45)
                    SettingsEventsList(eventLog: controller.eventLog)
                }
            }
        }
    }

    // MARK: - Helpers

    private func segmentedPills<T: Hashable>(
        options: [(T, String)],
        selection: Binding<T>
    ) -> some View {
        TahoeSegmentedControl(
            options: options.map { .init(value: $0.0, title: $0.1) },
            selection: selection,
            compact: true,
            equalWidth: false
        )
    }

    private func cardTitle(_ title: String, symbol: String) -> some View {
        HStack(spacing: 9) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(AearTheme.cerulean)
            Text(title)
                .font(AearFont.sectionTitle)
        }
    }

    private func addSpeakerAction() {
        let trimmed = newSpeakerName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        _ = transcript.addSpeaker(name: trimmed, isSelf: trimmed == "我")
        newSpeakerName = ""
    }

    private static let clock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm:ss"
        return formatter
    }()

    private var locationName: String {
        controller.storageStatus.primaryName.isEmpty ? "正在检查…" : controller.storageStatus.primaryName
    }

    private func setting<Value>(_ keyPath: WritableKeyPath<AppSettings, Value>) -> Binding<Value> {
        Binding(
            get: { controller.settings[keyPath: keyPath] },
            set: { value in controller.updateSettings { $0[keyPath: keyPath] = value } }
        )
    }

    private func scheduleTimeBinding(_ keyPath: WritableKeyPath<RecordingSchedule, Int>) -> Binding<Date> {
        Binding(
            get: {
                let mins = controller.settings.recordingSchedule[keyPath: keyPath]
                var comps = Calendar.current.dateComponents([.year, .month, .day], from: Date())
                comps.hour = mins / 60
                comps.minute = mins % 60
                return Calendar.current.date(from: comps) ?? Date()
            },
            set: { date in
                let comps = Calendar.current.dateComponents([.hour, .minute], from: date)
                let total = (comps.hour ?? 0) * 60 + (comps.minute ?? 0)
                controller.updateSettings { $0.recordingSchedule[keyPath: keyPath] = total }
            }
        )
    }

    private var retention: Binding<RetentionChoice> {
        Binding(
            get: {
                let days = controller.settings.retention.days
                return RetentionPolicy.presets.contains(days) ? .days(days) : .custom
            },
            set: { choice in
                switch choice {
                case .days(let days):
                    controller.updateSettings { $0.retention = RetentionPolicy(days: days) }
                case .custom:
                    let current = controller.settings.retention.days
                    let days = current.flatMap { RetentionPolicy.presets.contains($0) ? nil : $0 } ?? 14
                    controller.updateSettings { $0.retention = RetentionPolicy(days: days) }
                }
            }
        )
    }

    private var customDays: Binding<Int> {
        Binding(
            get: { controller.settings.retention.days ?? 1 },
            set: { days in controller.updateSettings { $0.retention = RetentionPolicy(days: days) } }
        )
    }
}

private struct HotkeyRecorderRow: View {
    @ObservedObject var controller: RecorderController
    @State private var isRecording = false
    @State private var monitor: Any?

    private var currentBinding: HotkeyBinding {
        controller.settings.hotkey ?? .toggleRecording
    }

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text("全局暂停 / 继续快捷键")
                    .font(AearFont.body)
                if isRecording {
                    Text("请按下新组合键（含 ⌘/⌥/⌃ 或 F1–F12），按 Esc 取消")
                        .font(AearFont.meta)
                        .foregroundStyle(AearTheme.cerulean)
                }
            }
            Spacer()
            if controller.settings.hotkey != nil && controller.settings.hotkey != .toggleRecording && !isRecording {
                Button("恢复默认") {
                    controller.updateSettings { $0.hotkey = nil }
                }
                .font(AearFont.meta)
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            Button {
                if isRecording {
                    stopRecording()
                } else {
                    startRecording()
                }
            } label: {
                Text(isRecording ? "等待按键…" : currentBinding.label)
                    .font(AearFont.mono)
                    .foregroundStyle(isRecording ? Color.white : Color.primary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        isRecording ? AnyShapeStyle(AearTheme.cerulean) : AnyShapeStyle(Color.primary.opacity(0.055)),
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(isRecording ? AearTheme.cerulean : AearTheme.glassBorder, lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)
            .help("点击后按下新快捷键即可修改")
        }
        .onDisappear {
            stopRecording()
        }
    }

    private func startRecording() {
        stopRecording()
        isRecording = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == 53 { // Esc cancels
                stopRecording()
                return nil
            }
            if let binding = HotkeyBinding.from(keyCode: event.keyCode, modifierFlags: event.modifierFlags) {
                controller.updateSettings { $0.hotkey = binding }
                stopRecording()
                return nil
            }
            return nil
        }
    }

    private func stopRecording() {
        isRecording = false
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }
}

private struct FlowSpeakerList: View {
    let speakers: [SpeakerRecord]
    let sampleCounts: [String: (enrolled: Int, labelled: Int)]
    let onEnroll: (SpeakerRecord) -> Void
    let onDelete: (SpeakerRecord) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(speakers) { speaker in
                let counts = sampleCounts[speaker.id] ?? (0, 0)
                HStack(spacing: 10) {
                    SpeakerPill(speakerID: speaker.id, label: speaker.name)
                    if speaker.isSelf {
                        Text("本人")
                            .font(AearFont.meta)
                            .foregroundStyle(.secondary)
                    }
                    Text(sampleBadgeText(counts))
                        .font(AearFont.meta)
                        .foregroundStyle((counts.enrolled + counts.labelled) > 0 ? AearTheme.cerulean : .secondary)
                    Spacer()
                    Button {
                        onEnroll(speaker)
                    } label: {
                        Label("录声纹", systemImage: "waveform.badge.plus")
                            .font(AearFont.metaMedium)
                    }
                    .controlSize(.small)
                    Button(role: .destructive) {
                        onDelete(speaker)
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("移除此说话人")
                }
                .padding(.vertical, 4)
            }
        }
    }

    private func sampleBadgeText(_ counts: (enrolled: Int, labelled: Int)) -> String {
        let total = counts.enrolled + counts.labelled
        if total == 0 { return "暂无声纹" }
        var parts: [String] = []
        if counts.enrolled > 0 { parts.append("录入 \(counts.enrolled) 段") }
        if counts.labelled > 0 { parts.append("标注 \(counts.labelled) 句") }
        return "已学声纹（\(parts.joined(separator: " + "))）"
    }
}

private struct SettingsInputMeterSection: View {
    @ObservedObject var meter: AudioMeterState
    let isRecording: Bool
    let deviceName: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Text("当前收音电平")
                    .font(AearFont.meta)
                    .foregroundStyle(.secondary)
                InputLevelMeter(
                    level: meter.currentLevel,
                    isRecording: isRecording && !meter.isAudioStalled
                )
                if isRecording, meter.isAudioStalled {
                    Text("无输入信号")
                        .font(AearFont.metaMedium)
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                } else {
                    Text(isRecording ? (deviceName.isEmpty ? "无设备" : deviceName) : "未在录音")
                        .font(AearFont.meta)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(.top, 2)

            if isRecording, meter.isAudioStalled {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text("「\(deviceName)」没有送来声音：蓝牙音频流可能已断流或麦克风已休眠，请重连设备或改用 USB 接收器。")
                        .font(AearFont.meta)
                        .foregroundStyle(.orange)
                }
            }
        }
        .onAppear { meter.beginObserving() }
        .onDisappear { meter.endObserving() }
    }
}

private struct SettingsEventsList: View {
    @ObservedObject var eventLog: EventLogState

    private static let clock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm:ss"
        return formatter
    }()

    var body: some View {
        if eventLog.events.isEmpty {
            Text("还没有事件记录")
                .font(AearFont.callout)
                .foregroundStyle(.secondary)
        } else {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(eventLog.events.prefix(30)) { event in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 8) {
                            Text(Self.clock.string(from: Date(timeIntervalSince1970: Double(event.timeMS) / 1000)))
                                .font(AearFont.mono)
                                .foregroundStyle(.secondary)
                            Text(event.kind.label)
                                .font(AearFont.calloutMedium)
                        }
                        if !event.message.isEmpty {
                            Text(event.message)
                                .font(AearFont.meta)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                }
            }
        }
    }
}

private struct WorkspaceProfilesCard: View {
    @ObservedObject var copilot: CopilotCoordinator
    @State private var draft: CopilotWorkspaceProfile?
    @State private var pendingDeletion: CopilotWorkspaceProfile?

    var body: some View {
        GlassCard(cornerRadius: 16, padding: 20) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Label("会前项目备战预设", systemImage: "folder")
                        .font(.headline)
                    Spacer()
                    Button("新增预设") { draft = CopilotWorkspaceProfile(name: "") }
                }
                Text("选择项目目录后，副驾可在会议中查找相关代码与文档资料。")
                    .font(AearFont.meta)
                    .foregroundStyle(.secondary)
                ForEach(copilot.workspaceProfiles) { profile in
                    let selected = profile.id == copilot.activeProfileID
                    Divider()
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(profile.name).lineLimit(1)
                            Text("\(profile.folderPaths.count) 个目录")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(selected ? "取消选用" : "选用") {
                            copilot.selectWorkspaceProfile(selected ? nil : profile.id)
                        }
                        Button("编辑") { draft = profile }
                        Button("删除", role: .destructive) { pendingDeletion = profile }
                    }
                }
            }
        }
        .sheet(item: $draft) { profile in
            WorkspaceProfileEditor(profile: profile) { updated in
                copilot.saveWorkspaceProfile(updated)
            }
        }
        .alert("删除预设「\(pendingDeletion?.name ?? "")」？", isPresented: Binding(
            get: { pendingDeletion != nil },
            set: { if !$0 { pendingDeletion = nil } }
        ), presenting: pendingDeletion) { profile in
            Button("删除", role: .destructive) { copilot.deleteWorkspaceProfile(id: profile.id) }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("保留本地文件和历史会议。")
        }
    }
}

private struct WorkspaceProfileEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var profile: CopilotWorkspaceProfile
    let onSave: (CopilotWorkspaceProfile) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("会前项目备战预设").font(.title2.bold())
            TextField("预设名称", text: $profile.name)
            TextField("本场目标（可选）", text: $profile.sessionGoal, axis: .vertical)
                .lineLimit(2...5)
            Button("选择项目目录…", action: chooseFolders)
            ScrollView {
                VStack(alignment: .leading) {
                    ForEach(profile.folderPaths, id: \.self) { path in
                        HStack {
                            Text(path).lineLimit(1).truncationMode(.middle).help(path)
                            Spacer()
                            Button("移除") { profile.folderPaths.removeAll { $0 == path } }
                        }
                    }
                }
            }
            .frame(height: 120)
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存并选用") {
                    profile.name = profile.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    profile.updatedMS = DayTime.nowMS()
                    onSave(profile)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(profile.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .textFieldStyle(.roundedBorder)
        .padding(24)
        .frame(width: 460)
    }

    private func chooseFolders() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            let path = url.standardizedFileURL.path
            if !profile.folderPaths.contains(path) { profile.folderPaths.append(path) }
        }
    }
}

private struct CloudDocsIntegrationCard: View {
    @ObservedObject var copilot: CopilotCoordinator
    @State private var quickLinkText = ""
    @State private var showFeishuAdvanced = false
    @State private var feishuAppID = ""
    @State private var feishuAppSecret = ""
    @State private var feishuManualToken = ""
    @State private var feishuBrand = "feishu"
    @State private var tencentToken = ""
    @State private var tencentEndpoint = CloudDocsConfiguration.defaultTencentMCPEndpoint
    @State private var tencentTestResult: (ok: Bool, message: String)?
    @State private var isTestingTencent = false
    @State private var discoveredFeishuSpaces: [FeishuRemoteSpace] = []
    @State private var discoveredTencentNodes: [TencentDocRemoteItem] = []
    @State private var showCachedList = false
    @State private var syncIntervalMinutes = 60

    var body: some View {
        GlassCard(cornerRadius: 16, padding: 20) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    Label("飞书 & 腾讯文档联通", systemImage: "cloud.fill")
                        .font(.headline)
                    Spacer()
                    if !copilot.cachedCloudDocs.isEmpty {
                        Text("已缓存 \(copilot.cachedCloudDocs.count) 篇")
                            .font(AearFont.meta)
                            .foregroundStyle(AearTheme.cerulean)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 3.5)
                            .background(AearTheme.cerulean.opacity(0.14), in: Capsule())
                    }
                    Button("打开本地缓存") {
                        copilot.openCloudDocsCacheInFinder()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                Text("支持直接贴飞书 / 腾讯文档链接秒拉，或绑定知识空间 / 目录定期增量同步为本地 Markdown。开会现场 <10ms 离线检索，零网络等待。")
                    .font(AearFont.meta)
                    .foregroundStyle(.secondary)

                // 1) Quick pull by pasting links
                HStack(spacing: 8) {
                    TextField("粘贴飞书文档 / Wiki 或腾讯文档（docs.qq.com）链接立即拉取…", text: $quickLinkText)
                        .textFieldStyle(.roundedBorder)
                    Button {
                        let input = quickLinkText
                        quickLinkText = ""
                        copilot.pullCloudDocs(fromText: input)
                    } label: {
                        HStack(spacing: 5) {
                            if copilot.isSyncingCloudDocs { ProgressView().controlSize(.mini) }
                            Text("立即拉取")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(AearTheme.cerulean)
                    .disabled(copilot.isSyncingCloudDocs || quickLinkText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                if let notice = copilot.cloudDocsNotice {
                    Text(notice)
                        .font(AearFont.meta)
                        .foregroundStyle(AearTheme.cerulean)
                }

                Divider().opacity(0.45)

                // 2) Feishu Section
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Text("飞书云文档 / 知识库")
                            .font(AearFont.bodyMedium)
                        if copilot.larkCLIStatus.available {
                            let label = copilot.larkCLIStatus.userName.map { "已自动复用本机 lark-cli（\($0)）" } ?? "已自动复用本机 lark-cli"
                            TahoeTagPill(text: label, style: .green, showDot: true)
                        } else {
                            TahoeTagPill(text: "未检测到本机 lark-cli", style: .neutral)
                        }
                        Spacer()
                        Button("浏览飞书知识空间") {
                            Task {
                                if let spaces = try? await copilot.browseFeishuWikiSpaces() {
                                    discoveredFeishuSpaces = spaces
                                }
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    if !discoveredFeishuSpaces.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("点击订阅并增量同步到本地：")
                                .font(AearFont.meta)
                                .foregroundStyle(.secondary)
                            ForEach(discoveredFeishuSpaces.prefix(8)) { space in
                                HStack {
                                    Text(space.name).font(AearFont.callout).lineLimit(1)
                                    Spacer()
                                    Button("订阅同步") {
                                        copilot.addCloudDocSubscription(CloudDocSubscription(
                                            platform: .feishu,
                                            kind: .wikiSpace,
                                            targetIDOrURL: space.spaceID,
                                            title: "飞书知识库 · \(space.name)",
                                            autoSyncIntervalMinutes: syncIntervalMinutes
                                        ))
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }
                            }
                        }
                        .padding(10)
                        .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }

                    DisclosureGroup("飞书开放平台 OAuth 扫码 / 自建应用凭证（无 lark-cli 时使用）", isExpanded: $showFeishuAdvanced) {
                        VStack(alignment: .leading, spacing: 10) {
                            Toggle("优先复用本机已登录的 lark-cli", isOn: Binding(
                                get: { copilot.cloudDocsConfig.preferLocalLarkCLI },
                                set: { copilot.saveCloudDocsSettings(preferLocalLarkCLI: $0) }
                            ))
                            .font(AearFont.callout)
                            .toggleStyle(.switch)

                            HStack(spacing: 10) {
                                Text("版本").font(AearFont.callout).frame(width: 74, alignment: .leading)
                                Picker("", selection: $feishuBrand) {
                                    Text("飞书中国版 (feishu.cn)").tag("feishu")
                                    Text("Lark 国际版 (larksuite.com)").tag("lark")
                                }
                                .labelsHidden()
                                .frame(width: 220)
                            }
                            HStack(spacing: 10) {
                                Text("App ID").font(AearFont.callout).frame(width: 74, alignment: .leading)
                                TextField("cli_xxxxxxxx", text: $feishuAppID)
                                    .textFieldStyle(.roundedBorder)
                                    .font(AearFont.mono)
                            }
                            HStack(spacing: 10) {
                                Text("App Secret").font(AearFont.callout).frame(width: 74, alignment: .leading)
                                SecureField("仅保存在系统钥匙串…", text: $feishuAppSecret)
                                    .textFieldStyle(.roundedBorder)
                                    .font(AearFont.mono)
                            }
                            HStack(spacing: 10) {
                                Text("用户 Token").font(AearFont.callout).frame(width: 74, alignment: .leading)
                                SecureField("可选：直接填 user_access_token", text: $feishuManualToken)
                                    .textFieldStyle(.roundedBorder)
                                    .font(AearFont.mono)
                            }
                            HStack(spacing: 8) {
                                Button("飞书浏览器扫码授权") {
                                    copilot.startFeishuBrowserOAuth(appID: feishuAppID, appSecret: feishuAppSecret, brand: feishuBrand)
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(AearTheme.cerulean)
                                .controlSize(.small)
                                .disabled(feishuAppID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || feishuAppSecret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                                Button("保存凭证") {
                                    copilot.saveCloudDocsSettings(
                                        feishuBrand: feishuBrand,
                                        feishuAppID: feishuAppID,
                                        feishuAppSecret: feishuAppSecret,
                                        feishuManualToken: feishuManualToken
                                    )
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                            Text("在飞书开放平台应用安全设置添加回调地址 http://127.0.0.1:24682/feishu/oauth/callback 即可一键扫码登录。")
                                .font(AearFont.meta)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.top, 8)
                    }
                    .font(AearFont.metaMedium)
                    .foregroundStyle(.secondary)
                }

                Divider().opacity(0.45)

                // 3) Tencent Docs Section
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Text("腾讯文档（官方 MCP 开放平台）")
                            .font(AearFont.bodyMedium)
                        Spacer()
                        Button("获取 Token ↗") {
                            if let url = URL(string: "https://docs.qq.com") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    HStack(spacing: 10) {
                        Text("API Token")
                            .font(AearFont.callout)
                            .frame(width: 74, alignment: .leading)
                        SecureField("登录 docs.qq.com → 更多操作 → 开放平台 获取", text: $tencentToken)
                            .textFieldStyle(.roundedBorder)
                            .font(AearFont.mono)
                        Button("保存") {
                            copilot.saveCloudDocsSettings(tencentEndpoint: tencentEndpoint, tencentToken: tencentToken)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(AearTheme.cerulean)
                        .controlSize(.small)
                    }

                    HStack(spacing: 8) {
                        Button {
                            isTestingTencent = true
                            let tok = tencentToken.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !tok.isEmpty {
                                copilot.saveCloudDocsSettings(tencentEndpoint: tencentEndpoint, tencentToken: tok)
                            }
                            Task {
                                let res = await copilot.testTencentDocsConnection(
                                    tokenOverride: tok.isEmpty ? nil : tok,
                                    endpoint: tencentEndpoint
                                )
                                tencentTestResult = res
                                isTestingTencent = false
                            }
                        } label: {
                            HStack(spacing: 5) {
                                if isTestingTencent { ProgressView().controlSize(.mini) }
                                Text(isTestingTencent ? "测试中…" : "测试连接")
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(isTestingTencent)

                        Button("浏览腾讯文档空间") {
                            Task {
                                if let nodes = try? await copilot.browseTencentSpaceNodes() {
                                    discoveredTencentNodes = nodes
                                }
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button("订阅我的空间根目录") {
                            copilot.addCloudDocSubscription(CloudDocSubscription(
                                platform: .tencentDocs,
                                kind: .folder,
                                targetIDOrURL: "",
                                title: "腾讯文档 · 我的空间",
                                autoSyncIntervalMinutes: syncIntervalMinutes
                            ))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        if let res = tencentTestResult {
                            Label(res.message, systemImage: res.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .font(AearFont.meta)
                                .foregroundStyle(res.ok ? Color(red: 0.16, green: 0.68, blue: 0.56) : .orange)
                                .lineLimit(2)
                        }
                    }

                    if !discoveredTencentNodes.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(discoveredTencentNodes.prefix(8)) { node in
                                HStack {
                                    Image(systemName: node.isFolder ? "folder" : "doc.text")
                                        .foregroundStyle(.secondary)
                                    Text(node.title).font(AearFont.callout).lineLimit(1)
                                    Spacer()
                                    if node.isFolder {
                                        Button("订阅目录") {
                                            copilot.addCloudDocSubscription(CloudDocSubscription(
                                                platform: .tencentDocs,
                                                kind: .folder,
                                                targetIDOrURL: node.fileID,
                                                title: "腾讯文档 · \(node.title)",
                                                autoSyncIntervalMinutes: syncIntervalMinutes
                                            ))
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.small)
                                    } else {
                                        Button("拉取") {
                                            copilot.pullCloudDocs(fromText: node.url)
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.small)
                                    }
                                }
                            }
                        }
                        .padding(10)
                        .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                }

                // 4) Subscriptions & Cached Documents
                if !copilot.cloudDocsConfig.subscriptions.isEmpty {
                    Divider().opacity(0.45)
                    VStack(alignment: .leading, spacing: 8) {
                        Text("已订阅的定时同步源")
                            .font(AearFont.calloutMedium)
                        ForEach(copilot.cloudDocsConfig.subscriptions) { sub in
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(sub.title).font(AearFont.callout).lineLimit(1)
                                    HStack(spacing: 8) {
                                        Text(sub.autoSyncIntervalMinutes > 0 ? "每 \(sub.autoSyncIntervalMinutes) 分钟增量同步" : "手动同步")
                                        if sub.lastSyncCount > 0 { Text("· \(sub.lastSyncCount) 篇") }
                                        if let err = sub.lastError { Text("· \(err)").foregroundStyle(.orange) }
                                    }
                                    .font(AearFont.meta)
                                    .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("立即同步") { copilot.syncCloudDocSubscription(id: sub.id) }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    .disabled(copilot.isSyncingCloudDocs)
                                Button(role: .destructive) {
                                    copilot.removeCloudDocSubscription(id: sub.id)
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.plain)
                                .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                if !copilot.cachedCloudDocs.isEmpty {
                    DisclosureGroup("已缓存云文档列表（\(copilot.cachedCloudDocs.count) 篇）", isExpanded: $showCachedList) {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(copilot.cachedCloudDocs.prefix(20)) { doc in
                                HStack(spacing: 8) {
                                    Text(doc.platform == .feishu ? "飞书" : "腾讯")
                                        .font(AearFont.meta)
                                        .foregroundStyle(AearTheme.cerulean)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(AearTheme.cerulean.opacity(0.12), in: Capsule())
                                    Text(doc.title).font(AearFont.callout).lineLimit(1)
                                    Spacer()
                                    if let url = URL(string: doc.sourceURL) {
                                        Button("原文档 ↗") { NSWorkspace.shared.open(url) }
                                            .buttonStyle(.plain)
                                            .font(AearFont.meta)
                                            .foregroundStyle(AearTheme.cerulean)
                                    }
                                    Button {
                                        copilot.removeCachedCloudDoc(id: doc.id)
                                    } label: {
                                        Image(systemName: "xmark.circle")
                                            .foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                        .padding(.top, 6)
                    }
                    .font(AearFont.metaMedium)
                    .foregroundStyle(.secondary)
                }
            }
        }
        .task {
            copilot.refreshCloudDocsState()
            feishuAppID = copilot.cloudDocsConfig.feishuAppID
            feishuBrand = copilot.cloudDocsConfig.feishuBrand
            tencentEndpoint = copilot.cloudDocsConfig.tencentMCPEndpoint
            let (secret, tTok) = await Task.detached(priority: .utility) {
                (
                    KeychainSecret.load(account: CloudDocsConfiguration.feishuAppSecretKeychainAccount) ?? "",
                    KeychainSecret.load(account: CloudDocsConfiguration.tencentDocsTokenKeychainAccount) ?? ""
                )
            }.value
            if feishuAppSecret.isEmpty { feishuAppSecret = secret }
            if tencentToken.isEmpty { tencentToken = tTok }
        }
    }
}
