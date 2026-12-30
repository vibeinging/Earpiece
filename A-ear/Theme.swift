import AearAudio
import AearCore
import SwiftUI

/// Comfortable macOS Chinese typography scale anchored to Pure Tahoe Spatial Glass (`dir-3`).
enum AearFont {
    static let heroTitle = Font.system(size: 25, weight: .bold)
    static let pageTitle = Font.system(size: 23, weight: .bold)
    static let sectionTitle = Font.system(size: 17, weight: .semibold)
    static let cardTitle = Font.system(size: 16, weight: .semibold)
    static let body = Font.system(size: 15)
    static let bodyMedium = Font.system(size: 15, weight: .medium)
    static let bodySemibold = Font.system(size: 15, weight: .semibold)
    static let callout = Font.system(size: 14)
    static let calloutMedium = Font.system(size: 14, weight: .medium)
    static let meta = Font.system(size: 12.5)
    static let metaMedium = Font.system(size: 12.5, weight: .medium)
    static let micro = Font.system(size: 11.5, weight: .medium)
    static let mono = Font.system(size: 12.5, design: .monospaced)
    static let timer = Font.system(size: 16, weight: .semibold, design: .monospaced)
}

/// Visual tokens and shared Pure Tahoe Spatial Glass primitives:
/// - Porcelain white document canvas + Cloud-Mist sidebar (zero card-in-card walls)
/// - Three restrained semantic colors answering "what does this mean to me?"
///   (Sky Blue = interactive / self / copyable, Coral Amber = recording / mentioned / mismatch, Pine Green = ready / done)
/// - True optical Liquid Glass reserved strictly for floating desktop panels.
enum AearTheme {
    /// Sky Blue (#2468F2): primary interactive focus, "我", copyable reply scripts, citations.
    static let cerulean = Color(red: 0.141, green: 0.408, blue: 0.949)
    static let ceruleanSoft = Color(red: 0.141, green: 0.408, blue: 0.949).opacity(0.11)

    /// Coral Amber (#E8642C): active recording pulse, "点名我", "事实出入".
    static let coralAmber = Color(red: 0.910, green: 0.392, blue: 0.173)
    static let coralAmberSoft = Color(red: 0.910, green: 0.392, blue: 0.173).opacity(0.12)

    /// Pine Turquoise Green (#12806A): local engine ready, completed todos, authorized state.
    static let pineGreen = Color(red: 0.071, green: 0.502, blue: 0.416)
    static let pineGreenSoft = Color(red: 0.071, green: 0.502, blue: 0.416).opacity(0.12)

    /// Subtle borders and highlights.
    static let glassBorder = Color.primary.opacity(0.08)
    static let glassHighlight = Color.white.opacity(0.65)

    // MARK: - Adaptive Semantic Inks & Surfaces

    static func ceruleanInk(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.541, green: 0.706, blue: 1.0)
            : Color(red: 0.082, green: 0.337, blue: 0.796)
    }

    static func ceruleanTintFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? cerulean.opacity(0.22)
            : Color(red: 0.918, green: 0.949, blue: 1.0)
    }

    static func coralInk(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 1.0, green: 0.690, blue: 0.533)
            : Color(red: 0.647, green: 0.251, blue: 0.055)
    }

    static func coralTintFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? coralAmber.opacity(0.22)
            : Color(red: 1.0, green: 0.941, blue: 0.902)
    }

    static func pineGreenInk(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.431, green: 0.906, blue: 0.784)
            : Color(red: 0.035, green: 0.412, blue: 0.325)
    }

    static func pineGreenTintFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? pineGreen.opacity(0.22)
            : Color(red: 0.886, green: 0.965, blue: 0.937)
    }

    static func neutralPillFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.white.opacity(0.08)
            : Color(red: 0.929, green: 0.941, blue: 0.961)
    }

    static func neutralPillInk(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.white.opacity(0.72)
            : Color(red: 0.345, green: 0.388, blue: 0.455)
    }

    static func canvasBackground(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.078, green: 0.090, blue: 0.114)
            : Color.white
    }

    static func sidebarBackground(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.102, green: 0.118, blue: 0.149)
            : Color(red: 0.961, green: 0.969, blue: 0.980)
    }

    static func sidebarSelection(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.white.opacity(0.095)
            : Color(red: 0.898, green: 0.918, blue: 0.945)
    }

    static func hairline(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.white.opacity(0.08)
            : Color(red: 0.922, green: 0.933, blue: 0.953)
    }

    static func subtleFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.white.opacity(0.05)
            : Color(red: 0.961, green: 0.969, blue: 0.980)
    }

    static func secondaryInk(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.white.opacity(0.60)
            : Color(red: 0.345, green: 0.388, blue: 0.455)
    }

    /// Deterministic calm pastel tint for a speaker pill ("我" always gets Sky Blue),
    /// adapted for crisp contrast in both Light and Dark mode.
    static func speakerColors(id: String?, label: String, colorScheme: ColorScheme = .light) -> (background: Color, foreground: Color) {
        let dark = colorScheme == .dark
        if id == "spk_self" || label == "我" {
            return (ceruleanTintFill(colorScheme), ceruleanInk(colorScheme))
        }
        let lightPalette: [(Color, Color)] = [
            (Color(red: 0.929, green: 0.941, blue: 0.961), Color(red: 0.255, green: 0.310, blue: 0.392)),
            (Color(red: 0.886, green: 0.965, blue: 0.937), Color(red: 0.035, green: 0.412, blue: 0.325)),
            (Color(red: 1.0, green: 0.941, blue: 0.902), Color(red: 0.647, green: 0.251, blue: 0.055)),
            (Color(red: 0.945, green: 0.925, blue: 0.996), Color(red: 0.36, green: 0.21, blue: 0.68)),
        ]
        let darkPalette: [(Color, Color)] = [
            (Color.white.opacity(0.10), Color.white.opacity(0.84)),
            (pineGreen.opacity(0.24), Color(red: 0.56, green: 0.94, blue: 0.84)),
            (coralAmber.opacity(0.24), Color(red: 1.0, green: 0.78, blue: 0.56)),
            (Color(red: 0.62, green: 0.46, blue: 0.96).opacity(0.26), Color(red: 0.82, green: 0.74, blue: 1.0)),
        ]
        let palette = dark ? darkPalette : lightPalette
        let key = id ?? label
        let hash = key.unicodeScalars.reduce(0) { ($0 &* 31) &+ Int($1.value) }
        return palette[abs(hash) % palette.count]
    }
}

// MARK: - Pure Tahoe Spatial Glass Shared Primitives

enum TahoeTagStyle {
    case blue
    case orange
    case green
    case neutral
}

/// Restrained semantic micro-capsule matching `.tag` in `dir-3.html`.
struct TahoeTagPill: View {
    @Environment(\.colorScheme) private var scheme
    let text: String
    var style: TahoeTagStyle = .neutral
    var symbol: String? = nil
    var showDot: Bool = false

    var body: some View {
        HStack(spacing: 4) {
            if showDot {
                Circle()
                    .fill(dotColor)
                    .frame(width: 6, height: 6)
            } else if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 10.5, weight: .semibold))
            }
            Text(text)
                .font(.system(size: 11.5, weight: .medium))
                .lineLimit(1)
        }
        .foregroundStyle(foreground)
        .padding(.horizontal, 8)
        .padding(.vertical, 2.5)
        .background(background, in: Capsule())
    }

    private var foreground: Color {
        switch style {
        case .blue: return AearTheme.ceruleanInk(scheme)
        case .orange: return AearTheme.coralInk(scheme)
        case .green: return AearTheme.pineGreenInk(scheme)
        case .neutral: return AearTheme.neutralPillInk(scheme)
        }
    }

    private var background: Color {
        switch style {
        case .blue: return AearTheme.ceruleanTintFill(scheme)
        case .orange: return AearTheme.coralTintFill(scheme)
        case .green: return AearTheme.pineGreenTintFill(scheme)
        case .neutral: return AearTheme.neutralPillFill(scheme)
        }
    }

    private var dotColor: Color {
        switch style {
        case .blue: return AearTheme.cerulean
        case .orange: return AearTheme.coralAmber
        case .green: return AearTheme.pineGreen
        case .neutral: return AearTheme.secondaryInk(scheme)
        }
    }
}

/// Pill segmented control matching `.segment` in `dir-3.html` (translucent track + crisp elevated thumb).
struct TahoeSegmentedControl<Value: Hashable>: View {
    @Environment(\.colorScheme) private var scheme
    struct Option: Identifiable {
        let value: Value
        let title: String
        var symbol: String? = nil
        var showDot: Bool = false
        var id: Value { value }
    }

    let options: [Option]
    @Binding var selection: Value
    var compact: Bool = false
    var equalWidth: Bool = true
    var onSelect: ((Value) -> Void)? = nil

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options) { option in
                let active = selection == option.value
                Button {
                    withAnimation(.spring(response: 0.22, dampingFraction: 0.86)) {
                        if let onSelect {
                            onSelect(option.value)
                        } else {
                            selection = option.value
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        if let symbol = option.symbol {
                            Image(systemName: symbol)
                                .font(.system(size: compact ? 11 : 12, weight: .semibold))
                        }
                        Text(option.title)
                            .font(.system(size: compact ? 12 : 13, weight: active ? .semibold : .medium))
                            .lineLimit(1)
                        if option.showDot {
                            Circle()
                                .fill(AearTheme.cerulean)
                                .frame(width: 6, height: 6)
                        }
                    }
                    .foregroundStyle(active ? Color.primary : AearTheme.secondaryInk(scheme))
                    .padding(.horizontal, compact ? 10 : 13)
                    .padding(.vertical, compact ? 4.5 : 5.5)
                    .frame(maxWidth: equalWidth ? .infinity : nil)
                    .background {
                        if active {
                            Capsule()
                                .fill(scheme == .dark ? Color.white.opacity(0.14) : Color.white)
                                .shadow(
                                    color: Color(red: 0.09, green: 0.17, blue: 0.27).opacity(scheme == .dark ? 0.30 : 0.12),
                                    radius: 3, x: 0, y: 1
                                )
                        }
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(
            scheme == .dark
                ? Color.white.opacity(0.06)
                : Color(red: 0.149, green: 0.220, blue: 0.318).opacity(0.065),
            in: Capsule()
        )
    }
}

/// Rounded square checkbox matching `dir-3.html` (`17×17pt`, pine-green `#12806A` when checked).
struct TahoeCheckbox: View {
    @Environment(\.colorScheme) private var scheme
    let isChecked: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                    .fill(isChecked ? AearTheme.pineGreen : Color.clear)
                    .frame(width: 17, height: 17)
                RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                    .strokeBorder(
                        isChecked
                            ? AearTheme.pineGreen
                            : (scheme == .dark ? Color.white.opacity(0.32) : Color(red: 0.592, green: 0.639, blue: 0.710)),
                        lineWidth: 1.5
                    )
                    .frame(width: 17, height: 17)
                if isChecked {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// True optical Liquid Glass modifier reserved strictly for floating desktop panels
/// (`StealthCopilotPanel`, `FloatingTodoPanel`, `QuickNotePanel`, `PlaybackCapsule`).
struct TahoeLiquidGlassModifier: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    let cornerRadius: CGFloat
    var isCapsule: Bool = false

    func body(content: Content) -> some View {
        let borderGradient = LinearGradient(
            colors: scheme == .dark
                ? [Color.white.opacity(0.22), Color.white.opacity(0.08)]
                : [Color.white.opacity(0.95), Color(red: 0.18, green: 0.27, blue: 0.42).opacity(0.12)],
            startPoint: .top,
            endPoint: .bottom
        )
        let veil = scheme == .dark
            ? Color(red: 0.105, green: 0.122, blue: 0.155).opacity(0.84)
            : Color.white.opacity(0.80)
        if isCapsule {
            content
                .background(.ultraThinMaterial, in: Capsule())
                .background(veil, in: Capsule())
                .overlay(Capsule().strokeBorder(borderGradient, lineWidth: 1))
        } else {
            let rect = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            content
                .background(.ultraThinMaterial, in: rect)
                .background(veil, in: rect)
                .overlay(rect.strokeBorder(borderGradient, lineWidth: 1))
        }
    }
}

extension View {
    func tahoeLiquidGlass(cornerRadius: CGFloat = 24) -> some View {
        modifier(TahoeLiquidGlassModifier(cornerRadius: cornerRadius, isCapsule: false))
    }

    func tahoeLiquidGlassCapsule() -> some View {
        modifier(TahoeLiquidGlassModifier(cornerRadius: 0, isCapsule: true))
    }
}

/// Quiet mist surface block for grouped form controls (Settings / Onboarding / Modals).
/// Reading canvases (`TimelineView`, `TodoListView`) stay borderless without nested boxes.
struct GlassCard<Content: View>: View {
    @Environment(\.colorScheme) private var scheme
    var cornerRadius: CGFloat = 14
    var padding: CGFloat = 18
    var elevated: Bool = false
    @ViewBuilder var content: () -> Content

    var body: some View {
        content()
            .padding(padding)
            .background(
                scheme == .dark
                    ? Color.white.opacity(0.045)
                    : Color(red: 0.969, green: 0.976, blue: 0.988),
                in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(
                        AearTheme.hairline(scheme),
                        lineWidth: 1
                    )
            )
            .shadow(
                color: elevated ? Color(red: 0.15, green: 0.23, blue: 0.35).opacity(scheme == .dark ? 0.24 : 0.06) : .clear,
                radius: elevated ? 10 : 0,
                x: 0,
                y: elevated ? 2 : 0
            )
    }
}

/// Small pastel pill identifying a speaker on a transcript row.
/// Automatic voice matches render softer with a subtle sparkle so the user can tell them apart
/// from labels confirmed by hand.
struct SpeakerPill: View {
    @Environment(\.colorScheme) private var colorScheme
    let speakerID: String?
    let label: String
    var isAuto: Bool = false
    var score: Double? = nil

    var body: some View {
        let style = AearTheme.speakerColors(id: speakerID, label: label, colorScheme: colorScheme)
        HStack(spacing: 3) {
            if isAuto {
                Image(systemName: "sparkles")
                    .font(.system(size: 9, weight: .semibold))
            }
            Text(label)
                .font(.system(size: 12, weight: .semibold))
        }
        .foregroundStyle(isAuto ? style.foreground.opacity(0.88) : style.foreground)
        .padding(.horizontal, 8)
        .padding(.vertical, 2.5)
        .background(isAuto ? style.background.opacity(0.65) : style.background, in: Capsule())
        .overlay(
            Capsule().strokeBorder(
                isAuto ? style.foreground.opacity(0.28) : Color.clear,
                style: StrokeStyle(lineWidth: 0.8, dash: [3, 2])
            )
        )
        .help(helpText)
    }

    private var helpText: String {
        guard isAuto else { return "点击更改说话人" }
        if let score {
            return "声纹自动匹配（相似度 \(Int((score * 100).rounded()))%），点击确认或修改"
        }
        return "根据相邻句子自动匹配，点击确认或修改"
    }
}

/// Glowing status dot (pulses softly while recording).
struct RecordingDot: View {
    let status: RecorderController.Status
    var size: CGFloat = 9

    var body: some View {
        ZStack {
            if status == .recording {
                Circle()
                    .fill(AearTheme.coralAmber.opacity(0.22))
                    .frame(width: size * 2.0, height: size * 2.0)
            } else if status == .standby {
                Circle()
                    .fill(AearTheme.pineGreen.opacity(0.18))
                    .frame(width: size * 2.0, height: size * 2.0)
            }
            Circle()
                .fill(dotColor)
                .frame(width: size, height: size)
        }
        .frame(width: size * 2.0, height: size * 2.0)
    }

    private var dotColor: Color {
        switch status {
        case .recording: return AearTheme.coralAmber
        case .standby: return AearTheme.pineGreen
        case .idle: return .secondary.opacity(0.45)
        case .paused, .failed: return .orange
        }
    }
}

/// Live audio waveform bars rendered inside a single `Canvas`.
struct LiveWaveformView: View {
    let levels: [Float]
    let isActive: Bool
    var barWidth: CGFloat = 3
    var spacing: CGFloat = 2.5
    var maxHeight: CGFloat = 22

    private var totalWidth: CGFloat {
        let count = levels.count
        guard count > 0 else { return 0 }
        return CGFloat(count) * barWidth + CGFloat(count - 1) * spacing
    }

    var body: some View {
        Canvas { context, size in
            let count = levels.count
            guard count > 0 else { return }
            let mid = Double(count - 1) / 2.0
            let denom = Double(max(1, count))
            for index in 0..<count {
                let level = levels[index]
                let centerWeight = 1.0 - abs(Double(index) - mid) / denom
                let raw = isActive ? max(0.22, Double(level) * (0.72 + 0.55 * centerWeight)) : 0.16
                let barHeight = max(4, maxHeight * raw)
                let x = CGFloat(index) * (barWidth + spacing)
                let y = (size.height - barHeight) / 2
                let rect = CGRect(x: x, y: y, width: barWidth, height: barHeight)
                let color = isActive ? AearTheme.coralAmber.opacity(0.55 + 0.45 * raw) : Color.secondary.opacity(0.28)
                context.fill(Path(roundedRect: rect, cornerRadius: barWidth / 2), with: .color(color))
            }
        }
        .frame(width: totalWidth, height: maxHeight)
    }
}

/// Observes `AudioMeterState` directly at the leaf so parent views never re-render on level ticks.
struct ObservedLiveWaveform: View {
    @ObservedObject var meter: AudioMeterState
    let isActive: Bool
    var barWidth: CGFloat = 3
    var spacing: CGFloat = 2.5
    var maxHeight: CGFloat = 22

    var body: some View {
        LiveWaveformView(
            levels: meter.levelHistory,
            isActive: isActive,
            barWidth: barWidth,
            spacing: spacing,
            maxHeight: maxHeight
        )
        .onAppear { meter.beginObserving() }
        .onDisappear { meter.endObserving() }
    }
}

/// Live dual-track call banner showing real-time mic ("我") and system audio ("对方") levels
/// rendered via single-pass `Canvas` without triggering parent view redraws.
struct DualTrackCallMeterBanner: View {
    @Environment(\.colorScheme) private var scheme
    @ObservedObject var meter: AudioMeterState
    let title: String
    var isMicMuted: Bool = false
    var isHardwareMuted: Bool = false
    var onToggleMicMute: (() -> Void)? = nil
    let onOpenPrivacy: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Image(systemName: "headphones")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(AearTheme.ceruleanInk(scheme))
                Text(title)
                    .font(AearFont.metaMedium)
                    .foregroundStyle(AearTheme.ceruleanInk(scheme))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                if let onToggleMicMute {
                    Button(action: onToggleMicMute) {
                        HStack(spacing: 3) {
                            Image(systemName: isMicMuted ? "mic.slash.fill" : "mic.slash")
                                .font(.system(size: 10, weight: .semibold))
                            Text(isMicMuted ? (isHardwareMuted ? "硬件闭麦" : "仅电脑声") : "闭麦听会")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .foregroundStyle(isMicMuted ? Color.white : AearTheme.ceruleanInk(scheme))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(
                            isMicMuted ? AearTheme.coralAmber : AearTheme.cerulean.opacity(0.12),
                            in: Capsule()
                        )
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .help(
                        isMicMuted
                            ? (isHardwareMuted
                                ? "检测到麦克风硬件已静音，已自动屏蔽环境底噪（点击可锁定手动闭麦）"
                                : "当前仅录制电脑系统声音，点击恢复麦克风双轨收音")
                            : "闭麦听会：通话中临时屏蔽麦克风环境音，仅录制电脑系统声音"
                    )
                }
            }

            HStack(spacing: 10) {
                trackMeter(label: isMicMuted ? "闭麦" : "左轨·我", level: isMicMuted ? 0 : meter.currentLevel, tint: AearTheme.pineGreen)
                trackMeter(label: "右轨·对方", level: meter.systemLevel, tint: AearTheme.cerulean)
            }

            if !meter.hasSystemAudioSignal {
                HStack(spacing: 6) {
                    Text("等待对方声音信号…")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("检查权限", action: onOpenPrivacy)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(AearTheme.ceruleanInk(scheme))
                        .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(AearTheme.ceruleanTintFill(scheme).opacity(0.75), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .onAppear { meter.beginObserving() }
        .onDisappear { meter.endObserving() }
    }

    private func trackMeter(label: String, level: Float, tint: Color) -> some View {
        HStack(spacing: 5) {
            Text(label)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.secondary)
            Canvas { context, size in
                let bars = 10
                let spacing: CGFloat = 2
                let barW = max(1.5, (size.width - CGFloat(bars - 1) * spacing) / CGFloat(bars))
                for i in 0..<bars {
                    let threshold = Float(i + 1) / Float(bars)
                    let lit = level >= threshold * 0.8
                    let rect = CGRect(x: CGFloat(i) * (barW + spacing), y: 0, width: barW, height: size.height)
                    context.fill(
                        Path(roundedRect: rect, cornerRadius: size.height / 2),
                        with: .color(lit ? tint : Color.primary.opacity(0.10))
                    )
                }
            }
            .frame(height: 5)
        }
        .frame(maxWidth: .infinity)
    }
}

/// Horizontal real-time microphone volume meter shown in Settings so the user can confirm
/// the selected microphone is actually picking up their voice.
struct InputLevelMeter: View {
    let level: Float
    let isRecording: Bool
    private let segments = 20

    var body: some View {
        Canvas { context, size in
            let spacing: CGFloat = 3
            let totalSpacing = CGFloat(segments - 1) * spacing
            let barWidth = max(2, (size.width - totalSpacing) / CGFloat(segments))
            for index in 0..<segments {
                let threshold = Float(index + 1) / Float(segments)
                let lit = isRecording && level >= threshold * 0.85
                let x = CGFloat(index) * (barWidth + spacing)
                let rect = CGRect(x: x, y: 0, width: barWidth, height: size.height)
                let color = lit ? barColor(for: index) : Color.primary.opacity(0.08)
                context.fill(Path(roundedRect: rect, cornerRadius: size.height / 2), with: .color(color))
            }
        }
        .frame(height: 7)
    }

    private func barColor(for index: Int) -> Color {
        if index >= segments - 4 { return AearTheme.coralAmber }
        if index >= segments - 9 { return Color.orange.opacity(0.85) }
        return AearTheme.pineGreen
    }
}

/// Shared native dropdown menu for picking the recording microphone directly inside Earpiece.
struct InputDeviceMenu<Label: View>: View {
    @ObservedObject var controller: RecorderController
    @ViewBuilder var label: () -> Label

    var body: some View {
        Menu {
            let sysDefault = controller.inputDevices.first(where: { $0.isDefault })?.name ?? AudioDevices.defaultInputName
            Button {
                controller.selectInputDevice(uid: nil, name: nil)
            } label: {
                if controller.settings.inputDeviceUID == nil {
                    SwiftUI.Label("跟随系统默认（\(sysDefault)）", systemImage: "checkmark")
                } else {
                    Text("跟随系统默认（\(sysDefault)）")
                }
            }

            let physical = controller.inputDevices.filter { !$0.isVirtual }
            let virtual = controller.inputDevices.filter { $0.isVirtual }

            if !physical.isEmpty {
                Divider()
                ForEach(physical) { device in
                    deviceButton(device)
                }
            }

            if !virtual.isEmpty {
                Divider()
                Section("虚拟音频设备") {
                    ForEach(virtual) { device in
                        deviceButton(device)
                    }
                }
            }

            Divider()
            Button("刷新设备列表") {
                controller.refreshInputDevices()
            }
            Button("打开系统声音设置…") {
                controller.openSystemSoundSettings()
            }
        } label: {
            label()
        }
        .menuStyle(.borderlessButton)
    }

    private func deviceButton(_ device: InputDevice) -> some View {
        let selected = controller.settings.inputDeviceUID == device.uid
        let title = "\(device.name)（\(device.transport)）\(device.isRunningSomewhere ? " · 通话中" : "")"
        return Button {
            controller.selectInputDevice(uid: device.uid, name: device.name)
        } label: {
            if selected {
                SwiftUI.Label(title, systemImage: "checkmark")
            } else {
                Text(title)
            }
        }
    }
}

/// Unified quick-action audio menu mounted in both Stealth HUD and MainWindow sidebar
/// so users can auto-detect or switch microphone, speaker output, and dual-track capture in 1 click.
struct AudioQuickSetupMenu<Label: View>: View {
    @ObservedObject var controller: RecorderController
    @ViewBuilder var label: () -> Label

    var body: some View {
        Menu {
            Button {
                controller.autoDetectAudioDevices()
            } label: {
                SwiftUI.Label("自动检测麦克风与外放", systemImage: "wand.and.stars")
            }

            Divider()

            Section("麦克风（左轨 · 我）") {
                let autoName = AudioDevices.preferredAutomaticInput(
                    from: controller.inputDevices,
                    inCall: controller.activeMeeting != nil
                )?.name ?? AudioDevices.defaultInputName
                Button {
                    controller.selectInputDevice(uid: nil, name: nil)
                } label: {
                    if controller.settings.inputDeviceUID == nil {
                        SwiftUI.Label("自动检测（\(autoName)）", systemImage: "checkmark")
                    } else {
                        Text("自动检测（\(autoName)）")
                    }
                }

                ForEach(controller.inputDevices.filter { !$0.isVirtual }) { device in
                    let selected = controller.settings.inputDeviceUID == device.uid
                    let title = "\(device.name)（\(device.transport)）\(device.isRunningSomewhere ? " · 通话中" : "")"
                    Button {
                        controller.selectInputDevice(uid: device.uid, name: device.name)
                    } label: {
                        if selected {
                            SwiftUI.Label(title, systemImage: "checkmark")
                        } else {
                            Text(title)
                        }
                    }
                }

                if controller.isSystemAudioActive {
                    Button {
                        controller.toggleCallMicMute()
                    } label: {
                        SwiftUI.Label(
                            controller.isEffectiveCallMicMuted ? "恢复麦克风双轨收音" : "闭麦听会（仅录对方声音）",
                            systemImage: controller.isEffectiveCallMicMuted ? "mic.fill" : "mic.slash"
                        )
                    }
                }
            }

            Divider()

            Section("外放设备与对方声音（右轨 · 对方）") {
                let realOutputs = controller.outputDevices.filter { !$0.isVirtual && !$0.isWirelessMicReceiver }
                let shownOutputs = realOutputs.isEmpty ? controller.outputDevices.filter { !$0.isVirtual } : realOutputs
                ForEach(shownOutputs) { out in
                    let title = "\(out.name)（\(out.transport)）"
                    Button {
                        controller.selectOutputDevice(out)
                    } label: {
                        if out.isDefault {
                            SwiftUI.Label(title, systemImage: "checkmark")
                        } else {
                            Text(title)
                        }
                    }
                }

                Divider()

                Button {
                    if controller.isManualSystemAudioOverrideActive {
                        controller.setManualSystemAudioOverride(false)
                    }
                    controller.setSystemAudioMode(.autoInMeeting)
                } label: {
                    if controller.settings.systemAudioMode == .autoInMeeting && !controller.isManualSystemAudioOverrideActive {
                        SwiftUI.Label("通话自动录对方声音（推荐）", systemImage: "checkmark")
                    } else {
                        Text("通话自动录对方声音（推荐）")
                    }
                }

                Button {
                    controller.toggleManualSystemAudio()
                } label: {
                    if controller.isManualSystemAudioOverrideActive {
                        SwiftUI.Label("正在录电脑外放（点击关闭）", systemImage: "checkmark")
                    } else {
                        Text("立即录电脑外放（讲座/视频）")
                    }
                }

                Button {
                    if controller.isManualSystemAudioOverrideActive {
                        controller.setManualSystemAudioOverride(false)
                    }
                    controller.setSystemAudioMode(.off)
                } label: {
                    if controller.settings.systemAudioMode == .off && !controller.isManualSystemAudioOverrideActive {
                        SwiftUI.Label("仅录麦克风（关闭系统声音）", systemImage: "checkmark")
                    } else {
                        Text("仅录麦克风（关闭系统声音）")
                    }
                }
            }

            Divider()

            Button("测试系统声音权限") {
                controller.testAndAuthorizeSystemAudio()
            }
            Button("音频与权限设置…") {
                controller.openAudioSettingsInApp()
            }
        } label: {
            label()
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
    }
}
