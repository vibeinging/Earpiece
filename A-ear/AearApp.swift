import AearAudio
import AearCore
import AppKit
import SwiftUI

@MainActor
private final class EarpieceAppDelegate: NSObject, NSApplicationDelegate {
    static var openMainWindow: (@MainActor () -> Void)?

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            Self.openMainWindow?()
        } else {
            sender.activate(ignoringOtherApps: true)
        }
        return true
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
        if #available(macOS 15.0, *) {
            AearModernApp.main()
        } else {
            AearLegacyApp.main()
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
    static func handleMenuBarAppear(
        didCheckOnboarding: inout Bool,
        controller: RecorderController,
        transcript: TranscriptController,
        updater: AppUpdateController,
        launchOverrides: AppEnvironment.Overrides,
        section: Binding<MainWindow.Section>,
        openWindow: OpenWindowAction
    ) {
        guard !didCheckOnboarding else { return }
        didCheckOnboarding = true
        EarpieceAppDelegate.openMainWindow = {
            NSApp.activate(ignoringOtherApps: true)
            openWindow(id: AearApp.mainWindowID)
        }
        if controller.needsOnboarding {
            NSApp.activate(ignoringOtherApps: true)
            openWindow(id: AearApp.onboardingWindowID)
        }
        if let target = launchOverrides.openSection {
            switch target {
            case "timeline", "records": section.wrappedValue = .records
            case "todos": section.wrappedValue = .todos
            case "settings": section.wrappedValue = .settings
            default: break
            }
            NSApp.activate(ignoringOtherApps: true)
            openWindow(id: AearApp.mainWindowID)
        }
        if launchOverrides.showFloatingTodo {
            transcript.showFloatingTodoPreview()
        }
        updater.startPeriodicChecks()
    }
}

@available(macOS 15.0, *)
private struct AearModernApp: App {
    @NSApplicationDelegateAdaptor(EarpieceAppDelegate.self) private var appDelegate
    @Environment(\.openWindow) private var openWindow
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
        MenuBarExtra {
            MenuBarPopover(controller: controller, transcript: transcript, copilot: copilot, updater: updater, section: $section)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: AearAppBootstrap.menuBarSymbol(for: controller))
                if controller.status == .recording {
                    Text(controller.menuBarTimeLabel)
                        .font(.caption)
                        .monospacedDigit()
                }
            }
            .onAppear {
                AearAppBootstrap.handleMenuBarAppear(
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
        .menuBarExtraStyle(.window)

        Window("耳返", id: AearApp.mainWindowID) {
            MainWindow(section: $section, recorder: controller, transcript: transcript, copilot: copilot, updater: updater)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1080, height: 720)
        .defaultLaunchBehavior(.suppressed)

        Window("欢迎使用耳返 Earpiece", id: AearApp.onboardingWindowID) {
            OnboardingView(recorder: controller, transcript: transcript) {
                dismissWindow(id: AearApp.onboardingWindowID)
                NSApp.activate(ignoringOtherApps: true)
                openWindow(id: AearApp.mainWindowID)
            }
        }
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(.suppressed)
    }
}

private struct AearLegacyApp: App {
    @NSApplicationDelegateAdaptor(EarpieceAppDelegate.self) private var appDelegate
    @Environment(\.openWindow) private var openWindow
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
        MenuBarExtra {
            MenuBarPopover(controller: controller, transcript: transcript, copilot: copilot, updater: updater, section: $section)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: AearAppBootstrap.menuBarSymbol(for: controller))
                if controller.status == .recording {
                    Text(controller.menuBarTimeLabel)
                        .font(.caption)
                        .monospacedDigit()
                }
            }
            .onAppear {
                AearAppBootstrap.handleMenuBarAppear(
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
        .menuBarExtraStyle(.window)

        Window("耳返", id: AearApp.mainWindowID) {
            MainWindow(section: $section, recorder: controller, transcript: transcript, copilot: copilot, updater: updater)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1080, height: 720)

        Window("欢迎使用耳返 Earpiece", id: AearApp.onboardingWindowID) {
            OnboardingView(recorder: controller, transcript: transcript) {
                dismissWindow(id: AearApp.onboardingWindowID)
                NSApp.activate(ignoringOtherApps: true)
                openWindow(id: AearApp.mainWindowID)
            }
        }
        .windowResizability(.contentSize)
    }
}
