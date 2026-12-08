import AppKit
import HelperShared
import NtfsmacGUI
import SwiftUI
import os.log

private let lifecycleLog = Logger(subsystem: "com.khr898.ntfsmac", category: "Lifecycle")

final class NtfsmacApplicationDelegate: NSObject, NSApplicationDelegate {
    private var singleInstanceGuard: SingleInstanceGuard?

    func applicationWillFinishLaunching(_ notification: Notification) {
        do {
            singleInstanceGuard = try SingleInstanceGuard()
        } catch SingleInstanceGuardError.alreadyRunning {
            lifecycleLog.notice("A second GUI instance was blocked")
            NSApplication.shared.terminate(nil)
        } catch {
            // Fail closed: two active GUI workflows are riskier than declining to launch when
            // the per-user lock cannot be acquired.
            lifecycleLog.error(
                "Unable to acquire the GUI instance lock: \(error.localizedDescription, privacy: .public)"
            )
            NSApplication.shared.terminate(nil)
        }
    }
}

/// Menu-bar agent (LSUIElement=true in Info.plist — no Dock icon, no main window). `MenuBarExtra`
/// (macOS 13+, native) covers the icon+popover shell. Feature content is `PopoverContentView`
/// (`gui/Views/PopoverContentView.swift`), which composes every Phase 3 feature unit into one view.
@main
struct NtfsmacApp: App {
    @NSApplicationDelegateAdaptor(NtfsmacApplicationDelegate.self) private var applicationDelegate
    @StateObject private var appState: AppState
    @StateObject private var driveScanner: DriveScanner
    @StateObject private var mountController: MountController
    @StateObject private var throughputMonitor: ThroughputMonitor
    @StateObject private var remountController: RemountController
    @StateObject private var diagnoseRunner: DiagnoseRunner
    @StateObject private var helperInstaller: HelperInstaller
    @StateObject private var helperUninstaller: HelperUninstaller
    @StateObject private var cliInstallChecker: CLIInstallChecker
    @StateObject private var settings = Settings()
    @StateObject private var navigation = PopoverNavigation()

    private let finderOpener = FinderOpener()
    private let helperClient: HelperClient
    @StateObject private var cliAutoStager: CLIAutoStager
    @StateObject private var appUpdateController = AppUpdateController()

    init() {
        exportAppProductDirectories(home: FileManager.default.homeDirectoryForCurrentUser)
        let appState = AppState()
        _appState = StateObject(wrappedValue: appState)
        let helperClient = HelperClient()
        self.helperClient = helperClient

        // See `DemoScaffold.swift`: inert unless NTFSMAC_UI_DEMO is explicitly set. Real installs
        // never set it, so this branch never runs outside a deliberate live-screen audit.
        if let demoMode = ProcessInfo.processInfo.environment["NTFSMAC_UI_DEMO"] {
            _driveScanner = StateObject(wrappedValue: DemoScaffold.driveScanner())
            _mountController = StateObject(wrappedValue: DemoScaffold.mountController(mode: demoMode, appState: appState))
            _remountController = StateObject(wrappedValue: DemoScaffold.remountController(appState: appState))
            _throughputMonitor = StateObject(wrappedValue: DemoScaffold.throughputMonitor())
        } else {
            _driveScanner = StateObject(wrappedValue: DriveScanner(helper: helperClient, diskEvents: DiskArbitrationEventMonitor()))
            _mountController = StateObject(wrappedValue: MountController(appState: appState))
            _remountController = StateObject(wrappedValue: RemountController(appState: appState))
            _throughputMonitor = StateObject(wrappedValue: ThroughputMonitor())
        }

        // See `DemoScaffold.swift`: separate axis from `NTFSMAC_INSTALL_DEMO` — orthogonal to mount
        // state. Inert unless NTFSMAC_INSTALL_DEMO is explicitly set; real installs never set it.
        let helperInstaller: HelperInstaller
        if let installOutcome = ProcessInfo.processInfo.environment["NTFSMAC_INSTALL_DEMO"] {
            helperInstaller = DemoScaffold.helperInstaller(outcome: installOutcome)
        } else {
            helperInstaller = HelperInstaller()
        }
        _helperInstaller = StateObject(wrappedValue: helperInstaller)

        // `cliAutoStager` needs the *same* `CLIInstallChecker` instance the popover observes, but
        // reading `self.cliInstallChecker` to build it would itself be a `self` read before every
        // stored property (including `cliAutoStager`, which has no default) is assigned — illegal
        // per Swift's struct definite-initialization rule. Using a local, exactly like
        // `appState`/`mountController` above, sidesteps that entirely.
        let cliInstallChecker = CLIInstallChecker()
        cliInstallChecker.check()
        _cliInstallChecker = StateObject(wrappedValue: cliInstallChecker)
        let cliAutoStager = CLIAutoStager(checker: cliInstallChecker)
        _cliAutoStager = StateObject(wrappedValue: cliAutoStager)
        _diagnoseRunner = StateObject(wrappedValue: DiagnoseRunner(setupContext: {
            DiagnoseSetupContext(
                helperReachable: helperInstaller.state == .installed,
                stagingDetail: cliAutoStager.phase.diagnosticDetail
            )
        }))

        let helperUninstaller = HelperUninstaller(onUninstallComplete: {
            helperInstaller.reset()
            cliInstallChecker.check()
        })
        _helperUninstaller = StateObject(wrappedValue: helperUninstaller)

    }

    var body: some Scene {
        MenuBarExtra {
            PopoverContentView(
                appState: appState,
                driveScanner: driveScanner,
                mountController: mountController,
                throughputMonitor: throughputMonitor,
                remountController: remountController,
                diagnoseRunner: diagnoseRunner,
                helperInstaller: helperInstaller,
                helperUninstaller: helperUninstaller,
                cliInstallChecker: cliInstallChecker,
                cliAutoStager: cliAutoStager,
                settings: settings,
                finderOpener: finderOpener,
                helperClient: helperClient,
                navigation: navigation,
                updater: appUpdateController
            )
            .popoverGlassBackground()
        } label: {
            // `ui/prototype.html`'s red menu-bar icon ("Error — Helper Missing", comp lines
            // 636-657) is driven by the helper install outcome, not `AppState.state` — these were
            // previously fully decoupled, so a denied/failed helper install left the icon grey.
            StatusIconView(state: helperInstaller.state.isDeniedOrFailed ? .error : appState.state)
                .accessibilityLabel("ntfsmac")
                .task {
                    driveScanner.startPolling()
                    mountController.startPolling { driveScanner.drives }
                }
                .task(id: helperInstaller.state) {
                    if helperInstaller.state == .installing || helperInstaller.state == .notChecked {
                        cliAutoStager.reset()
                    }
                    guard helperInstaller.state == .installed else { return }
                    await cliAutoStager.stageIfNeeded()
                    await driveScanner.refresh()
                }
        }
        .menuBarExtraStyle(.window)
    }
}
