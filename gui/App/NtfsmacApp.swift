import AppKit
import Combine
import HelperShared
import NtfsmacGUI
import SwiftUI
import os.log

private let lifecycleLog = Logger(subsystem: "com.khr898.ntfsmac", category: "Lifecycle")

final class NtfsmacApplicationDelegate: NSObject, NSApplicationDelegate {
    private var singleInstanceGuard: SingleInstanceGuard?
    private var shell: AppShell?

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

    func applicationDidFinishLaunching(_ notification: Notification) {
        shell = AppShell()
    }
}

/// Menu-bar agent (LSUIElement=true in Info.plist — no Dock icon, no main window). A plain AppKit
/// app on purpose: a SwiftUI `App` must declare a scene, and any scene (even an empty Settings
/// one) can open a stray window. The icon and panel are ntfsmac's own (`MenuBarPanelController`);
/// `PopoverContentView` is the whole panel.
@main
enum NtfsmacMain {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        let delegate = NtfsmacApplicationDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }
}

/// Owns every model for the app's lifetime, builds the menu-bar panel once the app is running,
/// and drives the work that does not wait for the panel to open (polling, setup after the helper
/// installs).
@MainActor
final class AppShell {
    private let appState: AppState
    private let driveScanner: DriveScanner
    private let mountController: MountController
    private let throughputMonitor: ThroughputMonitor
    private let remountController: RemountController
    private let diagnoseRunner: DiagnoseRunner
    private let helperInstaller: HelperInstaller
    private let helperUninstaller: HelperUninstaller
    private let cliInstallChecker: CLIInstallChecker
    private let cliAutoStager: CLIAutoStager
    private let settings = Settings()
    private let navigation = PopoverNavigation()
    private let presence = PanelPresence()
    private let finderOpener = FinderOpener()
    private let helperClient: HelperClient
    private let appUpdateController = AppUpdateController()

    private var panelController: MenuBarPanelController?
    private var helperStateSubscription: AnyCancellable?
    private var setupTask: Task<Void, Never>?

    init() {
        exportAppProductDirectories(home: FileManager.default.homeDirectoryForCurrentUser)
        appState = AppState()
        helperClient = HelperClient()

        // See `DemoScaffold.swift`: inert unless NTFSMAC_UI_DEMO is explicitly set. Real installs
        // never set it, so this branch never runs outside a deliberate live-screen audit.
        if let demoMode = ProcessInfo.processInfo.environment["NTFSMAC_UI_DEMO"] {
            driveScanner = DemoScaffold.driveScanner()
            mountController = DemoScaffold.mountController(mode: demoMode, appState: appState)
            remountController = DemoScaffold.remountController(appState: appState)
            throughputMonitor = DemoScaffold.throughputMonitor()
        } else {
            driveScanner = DriveScanner(helper: helperClient, diskEvents: DiskArbitrationEventMonitor())
            mountController = MountController(appState: appState)
            remountController = RemountController(appState: appState)
            throughputMonitor = ThroughputMonitor()
        }

        // See `DemoScaffold.swift`: separate axis from `NTFSMAC_UI_DEMO`. Inert unless
        // NTFSMAC_INSTALL_DEMO is explicitly set; real installs never set it.
        let helperInstaller: HelperInstaller
        if let installOutcome = ProcessInfo.processInfo.environment["NTFSMAC_INSTALL_DEMO"] {
            helperInstaller = DemoScaffold.helperInstaller(outcome: installOutcome)
        } else {
            helperInstaller = HelperInstaller()
        }
        self.helperInstaller = helperInstaller

        let cliInstallChecker = CLIInstallChecker()
        cliInstallChecker.check()
        self.cliInstallChecker = cliInstallChecker
        let cliAutoStager = CLIAutoStager(checker: cliInstallChecker)
        self.cliAutoStager = cliAutoStager
        diagnoseRunner = DiagnoseRunner(setupContext: {
            DiagnoseSetupContext(
                helperReachable: helperInstaller.state == .installed,
                stagingDetail: cliAutoStager.phase.diagnosticDetail
            )
        })
        helperUninstaller = HelperUninstaller(onUninstallComplete: {
            helperInstaller.reset()
            cliInstallChecker.check()
        })

        start()
    }

    private func start() {
        let iconState = helperInstaller.$state
            .combineLatest(appState.$state)
            .map { helperState, mountState in helperState.isDeniedOrFailed ? MountState.error : mountState }
            .eraseToAnyPublisher()

        panelController = MenuBarPanelController(presence: presence, iconState: iconState) {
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
                updater: appUpdateController,
                presence: presence
            )
        }

        driveScanner.startPolling()
        mountController.startPolling { [driveScanner] in driveScanner.drives }

        // Once the helper is installed, finish setup (stage the app's runtime) and list drives,
        // whether or not the panel is open. A new helper state cancels the previous attempt.
        helperStateSubscription = helperInstaller.$state
            .removeDuplicates()
            .sink { [weak self] state in self?.helperStateChanged(state) }
    }

    private func helperStateChanged(_ state: HelperInstallState) {
        setupTask?.cancel()
        if state == .installing || state == .notChecked {
            cliAutoStager.reset()
        }
        guard state == .installed else { return }
        setupTask = Task { [cliAutoStager, driveScanner] in
            await cliAutoStager.stageIfNeeded()
            guard !Task.isCancelled else { return }
            await driveScanner.refresh()
        }
    }
}
