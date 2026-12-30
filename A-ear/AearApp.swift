import AearAudio
import AearCore
import AppKit
import SwiftUI

@MainActor
private final class EarpieceAppDelegate: NSObject, NSApplicationDelegate {
    static var openMainWindow: (@MainActor () -> Void)?
    static var openOnboardingWindow: (@MainActor () -> Void)?
    static var needsOnboarding: (@MainActor () -> Bool)?
    private var windowCloseObserver: NSObjectProtocol?
    private var openAudioSettingsObserver: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        windowCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                AearAppBootstrap.scheduleAccessoryFallbackIfNoContentWindows()
            }
        }
        openAudioSettingsObserver = NotificationCenter.default.addObserver(
            forName: RecorderController.openAudioSettingsNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                Self.presentPrimaryWindow()
            }
        }

        let env = ProcessInfo.processInfo.environment
        let hasExplicitWindowOverride = !(env["EARPIECE_OPEN_WINDOW"] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .isEmpty
        let silentLoginLaunch = Self.wasLaunchedAsLoginItem() && !hasExplicitWindowOverride
        if silentLoginLaunch {
            NSApp.windows.filter(Self.isAppContentWindow).forEach { $0.orderOut(nil) }
            if NSApp.activationPolicy() != .accessory {
                NSApp.setActivationPolicy(.accessory)
            }
            return
        }

        Self.presentPrimaryWindow()
        DispatchQueue.main.async {
            Self.presentPrimaryWindow()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            if !Self.hasVisibleAppContentWindow() {
                Self.presentPrimaryWindow()
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // Floating HUD / Todo panels count as visible windows, so never gate on `!flag`.
        Self.presentPrimaryWindow()
        return true
    }

    static func wasLaunchedAsLoginItem() -> Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              event.eventClass == AEEventClass(kCoreEventClass),
              event.eventID == AEEventID(kAEOpenApplication),
              let propData = event.paramDescriptor(forKeyword: AEKeyword(keyAEPropData)) else {
            return false
        }
        return propData.enumCodeValue == DescType(keyAELaunchedAsLogInItem)
    }

    static func isAppContentWindow(_ window: NSWindow) -> Bool {
        guard !(window is NSPanel),
              window.level == .normal,
              (window.styleMask.contains(.titled) || window.styleMask.contains(.closable)),
              window.frame.width >= 300,
              window.frame.height >= 200 else {
            return false
        }
        let id = window.identifier?.rawValue ?? ""
        if id == AearApp.mainWindowID
            || id.hasSuffix("-\(AearApp.mainWindowID)")
            || id == AearApp.onboardingWindowID
            || id.hasSuffix("-\(AearApp.onboardingWindowID)") {
            return true
        }
        return window.title == "耳返" || window.title.contains("欢迎使用耳返")
    }

    static func hasVisibleAppContentWindow() -> Bool {
        NSApp.windows.contains { $0.isVisible && isAppContentWindow($0) }
    }

    static func findWindow(id: String, titleMatcher: (String) -> Bool) -> NSWindow? {
        NSApp.windows.first { window in
            guard !(window is NSPanel),
                  window.level == .normal,
                  (window.styleMask.contains(.titled) || window.styleMask.contains(.closable)) else {
                return false
            }
            let rawID = window.identifier?.rawValue ?? ""
            if rawID == id || rawID.hasSuffix("-\(id)") {
                return true
            }
            return titleMatcher(window.title)
        }
    }

    static func presentPrimaryWindow() {
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        if NSApp.isHidden {
            NSApp.unhide(nil)
        }

        let showOnboarding = Self.needsOnboarding?() ?? false
        var showedOnboardingWindow = false
        if showOnboarding {
            let existingOnboarding = findWindow(
                id: AearApp.onboardingWindowID,
                titleMatcher: { $0.contains("欢迎使用耳返") }
            )
            if existingOnboarding == nil || existingOnboarding?.isVisible == false {
                Self.openOnboardingWindow?()
            }
            if let win = findWindow(
                id: AearApp.onboardingWindowID,
                titleMatcher: { $0.contains("欢迎使用耳返") }
            ) {
                if win.isMiniaturized {
                    win.deminiaturize(nil)
                }
                win.makeKeyAndOrderFront(nil)
                win.orderFrontRegardless()
                showedOnboardingWindow = true
            }
        }

        if !showOnboarding || !showedOnboardingWindow {
            let existingMain = findWindow(
                id: AearApp.mainWindowID,
                titleMatcher: { $0 == "耳返" }
            )
            if existingMain == nil || existingMain?.isVisible == false {
                Self.openMainWindow?()
            }
            if let win = findWindow(
                id: AearApp.mainWindowID,
                titleMatcher: { $0 == "耳返" }
            ) {
                if win.isMiniaturized {
                    win.deminiaturize(nil)
                }
                win.makeKeyAndOrderFront(nil)
                win.orderFrontRegardless()
            }
        }

        NSApp.activate(ignoringOtherApps: true)
    }
}

@main
enum AearApp {
    static let mainWindowID = "main"
    static let onboardingWindowID = "onboarding"

    static func main() {
        if CommandLine.arguments.contains("--transcribe-worker") {
            SpeechEngine.runWorkerCLIAndExit(arguments: CommandLine.arguments)
        }
        if CommandLine.arguments.contains("--mcp-server") {
            runMCPServerAndExit(arguments: CommandLine.arguments)
        }
        if #available(macOS 15.0, *) {
            AearModernApp.main()
        } else {
            AearLegacyApp.main()
        }
    }

    private static func runMCPServerAndExit(arguments: [String]) -> Never {
        if let idx = arguments.firstIndex(of: "--data-dir"), idx + 1 < arguments.count {
            StorageLayout.useRoot(URL(fileURLWithPath: arguments[idx + 1], isDirectory: true))
        } else {
            StorageLayout.migrateLegacyDataDirectoryIfNeeded()
        }
        do {
            let store = try Store()
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.2.0"
            let server = EarpieceMCPServer.makeDefault(store: store, serverVersion: version)
            server.runStdioBlocking()
            exit(0)
        } catch {
            FileHandle.standardError.write(Data("Earpiece MCP server failed to open store: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }
}

private enum AearAppBootstrap {
    @MainActor
    static func make() -> (RecorderController, TranscriptController, CopilotCoordinator, AppEnvironment.Overrides) {
        let overrides = AppEnvironment.overrides(from: ProcessInfo.processInfo.environment)
        AppEnvironment.apply(overrides)
        do {
            if overrides.dataDirectory == nil {
                StorageLayout.migrateLegacyDataDirectoryIfNeeded()
                AppEnvironment.migrateLegacyDefaultsIfNeeded()
            }
            let store = try Store()
            let controller = RecorderController(store: store, settingsStore: SettingsStore(store: store), verification: overrides)
            EarpieceAppDelegate.needsOnboarding = { [weak controller] in
                controller?.needsOnboarding ?? false
            }
            let transcript = TranscriptController(store: store, settings: controller.settings) { [weak controller] kind, message in
                controller?.logEvent(kind, message)
            }
            let copilot = CopilotCoordinator(recorder: controller, transcript: transcript)
            transcript.isCallActiveProvider = controller.isCallActiveProvider
            controller.onChunkIndexed = { [weak transcript] in transcript?.kick() }
            controller.onSettingsChanged = { [weak transcript, weak copilot] settings in
                transcript?.applySettings(settings)
                copilot?.applySettings(settings)
            }
            controller.onRecordingStopped = { [weak transcript] in transcript?.stopLiveSession() }
            controller.onCallEnded = { [weak transcript] in transcript?.handleCallEnded() }
            controller.onActiveMeetingChanged = { [weak transcript, weak copilot] active in
                transcript?.setCallLiveCaptionActive(active)
                copilot?.handleCallStateChanged(isActive: active)
            }
            controller.onShutdown = { [weak copilot] in copilot?.shutdown() }
            controller.setLiveChunkStartHandler { [weak transcript] startMS in
                transcript?.startLiveSession(anchorMS: startMS)
            }
            controller.setDualLiveAudioHandler { [weak transcript] mic, system, active in
                transcript?.feedDualLivePCM(mic: mic, system: system, systemActive: active)
            }
            DispatchQueue.main.async {
                controller.launch()
                transcript.start()
                copilot.start()
                if overrides.showCopilotHUD { copilot.showHUD() }
            }
            return (controller, transcript, copilot, overrides)
        } catch {
            let alert = NSAlert()
            alert.alertStyle = .critical
            alert.messageText = "耳返打不开自己的数据库"
            alert.informativeText = "\(error.localizedDescription)\n\n位置：\(StorageLayout.databaseURL.path)"
            alert.runModal()
            exit(1)
        }
    }

    @MainActor
    static func menuBarSymbol(for controller: RecorderController) -> String {
        switch controller.status {
        case .idle, .standby: return "ear"
        case .recording:
            return (controller.isSystemAudioActive && controller.activeMeeting != nil)
                ? "waveform.and.person.filled"
                : "ear.badge.waveform"
        case .paused, .failed: return "exclamationmark.triangle.fill"
        }
    }

    @MainActor
    static func bindOpenWindow(_ openWindow: OpenWindowAction) {
        EarpieceAppDelegate.openMainWindow = {
            if NSApp.activationPolicy() != .regular {
                NSApp.setActivationPolicy(.regular)
            }
            openWindow(id: AearApp.mainWindowID)
            NSApp.activate(ignoringOtherApps: true)
        }
        EarpieceAppDelegate.openOnboardingWindow = {
            if NSApp.activationPolicy() != .regular {
                NSApp.setActivationPolicy(.regular)
            }
            openWindow(id: AearApp.onboardingWindowID)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    @MainActor
    static func handleAppAppear(
        didCheckOnboarding: inout Bool,
        controller: RecorderController,
        transcript: TranscriptController,
        updater: AppUpdateController,
        launchOverrides: AppEnvironment.Overrides,
        section: Binding<MainWindow.Section>,
        openWindow: OpenWindowAction
    ) {
        bindOpenWindow(openWindow)
        guard !didCheckOnboarding else { return }
        didCheckOnboarding = true
        if controller.needsOnboarding {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
            openWindow(id: AearApp.onboardingWindowID)
        }
        if let target = launchOverrides.openSection {
            switch target {
            case "timeline", "records": section.wrappedValue = .records
            case "chat", "ai": section.wrappedValue = .chat
            case "todos": section.wrappedValue = .todos
            case "settings": section.wrappedValue = .settings
            default: break
            }
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
            openWindow(id: AearApp.mainWindowID)
        }
        if launchOverrides.showFloatingTodo {
            transcript.showFloatingTodoPreview()
        }
        updater.startPeriodicChecks()
    }

    @MainActor
    static func mainWindowDidAppear() {
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    @MainActor
    static func scheduleAccessoryFallbackIfNoContentWindows() {
        DispatchQueue.main.async {
            if !EarpieceAppDelegate.hasVisibleAppContentWindow(),
               NSApp.activationPolicy() != .accessory {
                NSApp.setActivationPolicy(.accessory)
            }
        }
    }

    @MainActor
    static func mainWindowDidDisappear() {
        scheduleAccessoryFallbackIfNoContentWindows()
    }
}

private struct OpenWindowBridge<Content: View>: View {
    @Environment(\.openWindow) private var openWindow
    @ViewBuilder let content: (OpenWindowAction) -> Content

    var body: some View {
        content(bindAndReturn(openWindow))
            .onAppear {
                AearAppBootstrap.bindOpenWindow(openWindow)
            }
    }

    private func bindAndReturn(_ action: OpenWindowAction) -> OpenWindowAction {
        DispatchQueue.main.async {
            AearAppBootstrap.bindOpenWindow(action)
        }
        return action
    }
}

@available(macOS 15.0, *)
private struct AearModernApp: App {
    @NSApplicationDelegateAdaptor(EarpieceAppDelegate.self) private var appDelegate
    @Environment(\.dismissWindow) private var dismissWindow
    @StateObject private var controller: RecorderController
    @StateObject private var transcript: TranscriptController
    @StateObject private var copilot: CopilotCoordinator
    @StateObject private var updater = AppUpdateController()
    @State private var section = MainWindow.Section.records
    @State private var didCheckOnboarding = false
    private let launchOverrides: AppEnvironment.Overrides

    init() {
        let (controller, transcript, copilot, overrides) = AearAppBootstrap.make()
        _controller = StateObject(wrappedValue: controller)
        _transcript = StateObject(wrappedValue: transcript)
        _copilot = StateObject(wrappedValue: copilot)
        self.launchOverrides = overrides
    }

    var body: some Scene {
        Window("耳返", id: AearApp.mainWindowID) {
            OpenWindowBridge { openWindow in
                MainWindow(section: $section, recorder: controller, transcript: transcript, copilot: copilot, updater: updater)
                    .onAppear {
                        AearAppBootstrap.handleAppAppear(
                            didCheckOnboarding: &didCheckOnboarding,
                            controller: controller,
                            transcript: transcript,
                            updater: updater,
                            launchOverrides: launchOverrides,
                            section: $section,
                            openWindow: openWindow
                        )
                        AearAppBootstrap.mainWindowDidAppear()
                    }
                    .onDisappear {
                        AearAppBootstrap.mainWindowDidDisappear()
                    }
            }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1080, height: 720)

        MenuBarExtra {
            MenuBarPopover(controller: controller, transcript: transcript, copilot: copilot, updater: updater, section: $section)
        } label: {
            OpenWindowBridge { openWindow in
                HStack(spacing: 4) {
                    Image(systemName: AearAppBootstrap.menuBarSymbol(for: controller))
                    if controller.status == .recording {
                        Text(controller.menuBarTimeLabel)
                            .font(.caption)
                            .monospacedDigit()
                    }
                }
                .onAppear {
                    AearAppBootstrap.handleAppAppear(
                        didCheckOnboarding: &didCheckOnboarding,
                        controller: controller,
                        transcript: transcript,
                        updater: updater,
                        launchOverrides: launchOverrides,
                        section: $section,
                        openWindow: openWindow
                    )
                }
            }
        }
        .menuBarExtraStyle(.window)

        Window("欢迎使用耳返 Earpiece", id: AearApp.onboardingWindowID) {
            OpenWindowBridge { openWindow in
                OnboardingView(recorder: controller, transcript: transcript) {
                    dismissWindow(id: AearApp.onboardingWindowID)
                    NSApp.activate(ignoringOtherApps: true)
                    openWindow(id: AearApp.mainWindowID)
                }
            }
        }
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(.suppressed)
    }
}

private struct AearLegacyApp: App {
    @NSApplicationDelegateAdaptor(EarpieceAppDelegate.self) private var appDelegate
    @Environment(\.dismissWindow) private var dismissWindow
    @StateObject private var controller: RecorderController
    @StateObject private var transcript: TranscriptController
    @StateObject private var copilot: CopilotCoordinator
    @StateObject private var updater = AppUpdateController()
    @State private var section = MainWindow.Section.records
    @State private var didCheckOnboarding = false
    private let launchOverrides: AppEnvironment.Overrides

    init() {
        let (controller, transcript, copilot, overrides) = AearAppBootstrap.make()
        _controller = StateObject(wrappedValue: controller)
        _transcript = StateObject(wrappedValue: transcript)
        _copilot = StateObject(wrappedValue: copilot)
        self.launchOverrides = overrides
    }

    var body: some Scene {
        Window("耳返", id: AearApp.mainWindowID) {
            OpenWindowBridge { openWindow in
                MainWindow(section: $section, recorder: controller, transcript: transcript, copilot: copilot, updater: updater)
                    .onAppear {
                        AearAppBootstrap.handleAppAppear(
                            didCheckOnboarding: &didCheckOnboarding,
                            controller: controller,
                            transcript: transcript,
                            updater: updater,
                            launchOverrides: launchOverrides,
                            section: $section,
                            openWindow: openWindow
                        )
                        AearAppBootstrap.mainWindowDidAppear()
                    }
                    .onDisappear {
                        AearAppBootstrap.mainWindowDidDisappear()
                    }
            }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1080, height: 720)

        MenuBarExtra {
            MenuBarPopover(controller: controller, transcript: transcript, copilot: copilot, updater: updater, section: $section)
        } label: {
            OpenWindowBridge { openWindow in
                HStack(spacing: 4) {
                    Image(systemName: AearAppBootstrap.menuBarSymbol(for: controller))
                    if controller.status == .recording {
                        Text(controller.menuBarTimeLabel)
                            .font(.caption)
                            .monospacedDigit()
                    }
                }
                .onAppear {
                    AearAppBootstrap.handleAppAppear(
                        didCheckOnboarding: &didCheckOnboarding,
                        controller: controller,
                        transcript: transcript,
                        updater: updater,
                        launchOverrides: launchOverrides,
                        section: $section,
                        openWindow: openWindow
                    )
                }
            }
        }
        .menuBarExtraStyle(.window)

        Window("欢迎使用耳返 Earpiece", id: AearApp.onboardingWindowID) {
            OpenWindowBridge { openWindow in
                OnboardingView(recorder: controller, transcript: transcript) {
                    dismissWindow(id: AearApp.onboardingWindowID)
                    NSApp.activate(ignoringOtherApps: true)
                    openWindow(id: AearApp.mainWindowID)
                }
            }
        }
        .windowResizability(.contentSize)
    }
}
