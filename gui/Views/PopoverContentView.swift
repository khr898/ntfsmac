import SwiftUI
import AppKit

/// Assembles GUI-PLAN.md's "Popover — idle" / "Popover — mounted" / "Read-only (dirty) state" /
/// "Error state" tables into the single popover `NtfsmacApp.swift` presents; every subview used
/// here is unmodified, already-reviewed production code — this file only composes them per the
/// state machine `AppState.state` already defines.
/// Header status dot (comp's `dotPulseGreen`/`dotPulseYellow` keyframes) — pulses for every
/// active/mounted state, static for idle/error, same opacity-fade technique `StatusIconView`
/// already uses for the tray icon (no `.symbolEffect`, stays macOS 13.0-compatible).
/// No-drives empty-state copy, extracted as testable constants (same pattern as
/// `DirtyBanner.bannerCopy`) — `PopoverStateRenderTests` renders to an `ImageRenderer` image
/// which can't be grepped for text, so the strings live here for `EmptyStateCopyTests`.
enum EmptyStateCopy {
    static let title = "No NTFS / ext drives connected"
    static let subtitle = "Connect an NTFS or ext drive to\nget started"
}

/// "Other available devices" section copy — the unmounted-drives list shown below the mounted
/// list when one or more drives are already mounted. Says "devices" (not "drives") and only
/// renders once something is primary: before mounting, the detected drives are just "the drives",
/// not "other", so the labeled section is suppressed in the idle state. Mirrors
/// `EmptyStateCopy`'s testable-constant pattern.
enum OtherAvailableCopy {
    static let label = "Other available devices"
}

/// Pure gating decision for the "Other available devices" section, extracted from the view so the
/// idle-vs-mounted behavior is testable without rendering an image. The section (header + small
/// Refresh button) renders whenever a drive is mounted — it must stay visible even when no
/// unmounted drive is currently listed, so the Refresh button stays available to re-scan for
/// newly connected drives without unmounting first. The per-drive rows render only when
/// `rowsRender(availableCount:)` is true (at least one unmounted drive detected).
enum OtherAvailableSection {
    /// Header + Refresh button render iff a drive is mounted (never in the idle state — there the
    /// detected drives are the primary list, not "other").
    static func shouldRender(isMounted: Bool) -> Bool { isMounted }

    /// Per-drive rows render only when at least one unmounted drive is actually available.
    static func rowsRender(availableCount: Int) -> Bool { availableCount > 0 }
}

private struct HeaderStatusDot: View {
    let color: Color
    let isPulsing: Bool
    @State private var isDim = false

    var body: some View {
        Circle().fill(color).frame(width: 9, height: 9)
            .opacity(isPulsing && isDim ? 0.45 : 1.0)
            .onAppear {
                guard isPulsing else { return }
                withAnimation(.easeInOut(duration: 1.3).repeatForever(autoreverses: true)) { isDim = true }
            }
            .accessibilityHidden(true)
    }
}

/// Which page the panel shows. Resolved from setup state in one place, so a change of page is a
/// single value change SwiftUI can animate.
public enum PopoverPage: Hashable, Sendable {
    case settings, fullDiskAccess, installHelper, finishSetup, drives

    public static func resolve(
        showingSettings: Bool, needsFullDiskAccess: Bool, helperInstalled: Bool, runtimeInstalled: Bool
    ) -> PopoverPage {
        if showingSettings { return .settings }
        if needsFullDiskAccess { return .fullDiskAccess }
        if !helperInstalled { return .installHelper }
        if !runtimeInstalled { return .finishSetup }
        return .drives
    }
}

/// Shared motion so every page change and control feels the same.
enum PanelMotion {
    static let pageChange = Animation.spring(response: 0.32, dampingFraction: 0.88)
    /// Settings slides in from the right, like a pushed page.
    static var settingsTransition: AnyTransition { .move(edge: .trailing).combined(with: .opacity) }
    static var pageTransition: AnyTransition { .opacity.combined(with: .scale(scale: 0.98, anchor: .top)) }
}

public struct PopoverContentView: View {
    @ObservedObject public var appState: AppState
    @ObservedObject public var driveScanner: DriveScanner
    @ObservedObject public var mountController: MountController
    @ObservedObject public var throughputMonitor: ThroughputMonitor
    @ObservedObject public var remountController: RemountController
    @ObservedObject public var diagnoseRunner: DiagnoseRunner
    @ObservedObject public var helperInstaller: HelperInstaller
    @ObservedObject public var helperUninstaller: HelperUninstaller
    @StateObject private var quitSequence = QuitSequence()
    @ObservedObject public var cliInstallChecker: CLIInstallChecker
    @ObservedObject public var cliAutoStager: CLIAutoStager
    @ObservedObject public var settings: Settings
    @ObservedObject public var updater: AppUpdateController
    /// Open/closed state of the menu-bar panel (it is never torn down, so appear/disappear
    /// no longer mean "the user is looking").
    @ObservedObject public var presence: PanelPresence
    @StateObject private var navigation: PopoverNavigation
    public let finderOpener: FinderOpener
    public let helperClient: HelperClient

    @Environment(\.colorScheme) private var colorScheme
    @State private var diagnosePresentation = DiagnosePanelPresentation()
    @State private var securityPresentation = SecurityIndicatorsPresentation()
    @State private var showFDAPrompt = false
    @State private var bitLockerDrive: Drive?
    @State private var bitLockerRecoveryKey = ""
    @FocusState private var bitLockerFieldFocused: Bool
    @State private var isExecutingStartupPipeline = false

    public init(
        appState: AppState,
        driveScanner: DriveScanner,
        mountController: MountController,
        throughputMonitor: ThroughputMonitor,
        remountController: RemountController,
        diagnoseRunner: DiagnoseRunner,
        helperInstaller: HelperInstaller,
        helperUninstaller: HelperUninstaller,
        cliInstallChecker: CLIInstallChecker,
        cliAutoStager: CLIAutoStager,
        settings: Settings,
        finderOpener: FinderOpener,
        helperClient: HelperClient,
        navigation: PopoverNavigation,
        updater: AppUpdateController = AppUpdateController(),
        presence: PanelPresence = PanelPresence(isOpen: true)
    ) {
        self.appState = appState
        self.driveScanner = driveScanner
        self.mountController = mountController
        self.throughputMonitor = throughputMonitor
        self.remountController = remountController
        self.diagnoseRunner = diagnoseRunner
        self.helperInstaller = helperInstaller
        self.helperUninstaller = helperUninstaller
        self.cliInstallChecker = cliInstallChecker
        self.cliAutoStager = cliAutoStager
        self.settings = settings
        self.finderOpener = finderOpener
        self.helperClient = helperClient
        self.updater = updater
        self.presence = presence
        _navigation = StateObject(wrappedValue: navigation)
    }

    /// Source-compatible initializer matching the original public surface. The production app
    /// supplies its long-lived uninstaller/navigation objects through the designated initializer.
    public init(
        appState: AppState,
        driveScanner: DriveScanner,
        mountController: MountController,
        throughputMonitor: ThroughputMonitor,
        remountController: RemountController,
        diagnoseRunner: DiagnoseRunner,
        helperInstaller: HelperInstaller,
        cliInstallChecker: CLIInstallChecker,
        cliAutoStager: CLIAutoStager,
        settings: Settings,
        finderOpener: FinderOpener,
        helperClient: HelperClient,
        updater: AppUpdateController = AppUpdateController()
    ) {
        self.init(
            appState: appState,
            driveScanner: driveScanner,
            mountController: mountController,
            throughputMonitor: throughputMonitor,
            remountController: remountController,
            diagnoseRunner: diagnoseRunner,
            helperInstaller: helperInstaller,
            helperUninstaller: HelperUninstaller(),
            cliInstallChecker: cliInstallChecker,
            cliAutoStager: cliAutoStager,
            settings: settings,
            finderOpener: finderOpener,
            helperClient: helperClient,
            navigation: PopoverNavigation(),
            updater: updater
        )
    }

    public var body: some View {
        popoverRootView
            .onChange(of: mountController.errorMessage) { newValue in
                if newValue == "FDA_REQUIRED" {
                    showFDAPrompt = true
                }
            }
            .onChange(of: helperInstaller.state) { newState in
                guard newState == .installed else { return }
                Task {
                    await executeStartupHealthPipeline()
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .ntfsmacOpenSettings)) { _ in
                navigation.showSettings()
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                Task {
                    await executeStartupHealthPipeline()
                }
            }
            .onAppear { panelVisibilityChanged(presence.isOpen) }
            .onChange(of: presence.isOpen) { isOpen in panelVisibilityChanged(isOpen) }
            .onChange(of: mountController.mountedDriveIDs) { ids in
                driveScanner.mountedDeviceIDs = ids
            }
            .onChange(of: remountController.isRemounting) { remounting in
                // A remount starts a new session; re-measure instead of showing the old one.
                guard !remounting else { return }
                Task { await mountController.refreshSecurity() }
            }
            .task {
                await executeStartupHealthPipeline()
            }
    }

    private var page: PopoverPage {
        PopoverPage.resolve(
            showingSettings: navigation.page == .settings,
            needsFullDiskAccess: showFDAPrompt,
            helperInstalled: helperInstaller.state == .installed,
            runtimeInstalled: cliInstallChecker.isInstalled
        )
    }

    /// One page at a time; a change of page slides/fades as one animation while the panel
    /// glides to the new page's height.
    private var popoverRootView: some View {
        ZStack(alignment: .top) {
            currentPage
                .id(page)
                .transition(page == .settings ? PanelMotion.settingsTransition : PanelMotion.pageTransition)
        }
        .animation(PanelMotion.pageChange, value: page)
    }

    @ViewBuilder
    private var currentPage: some View {
        switch page {
        case .settings:
            PreferencesView(
                settings: settings,
                installer: helperInstaller,
                uninstaller: helperUninstaller,
                updater: updater,
                hasActiveMounts: !mountController.mountedDrives.isEmpty,
                onBack: navigation.showMain
            )
        case .fullDiskAccess:
            FDAPromptView(
                // Stays up until the helper really has access: reopening the panel re-checks.
                onOpenSettings: { NSWorkspace.shared.open(FDAPromptCopy.settingsURL) },
                onRevealHelper: {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: FDAPromptCopy.helperPath)])
                },
                onCancel: {
                    showFDAPrompt = false
                    mountController.clearError()
                }
            )
        case .installHelper:
            FirstRunView(
                installer: helperInstaller,
                diagnoseRunner: diagnoseRunner,
                onOpenSettings: navigation.showSettings,
                onQuit: quit
            )
        case .finishSetup:
            // The app runs from its own runtime tree (D8), staged by the helper: without it
            // nothing below can work, so show setup progress or why it failed, never a dead UI.
            CLIMissingView(
                checker: cliInstallChecker,
                stager: cliAutoStager,
                onOpenSettings: navigation.showSettings,
                onQuit: quit
            )
        case .drives:
            mainContent
        }
    }

    /// Opening the panel re-checks health and drives; closing it stops the visible-only polling
    /// and returns to the main page, so the next open starts where the user expects.
    private func panelVisibilityChanged(_ isOpen: Bool) {
        driveScanner.setPopoverVisible(isOpen)
        mountController.setPopoverVisible(isOpen)
        if isOpen {
            driveScanner.mountedDeviceIDs = mountController.mountedDriveIDs
            Task { await executeStartupHealthPipeline() }
        } else {
            navigation.showMain()
            // Never keep a half-typed BitLocker key around after the panel closes.
            if bitLockerDrive != nil || mountController.credentialRequiredDeviceID != nil {
                bitLockerRecoveryKey = ""
                bitLockerDrive = nil
                mountController.dismissCredentialRequest()
            }
        }
    }

    /// Only the helper's definite "no" means Full Disk Access is missing. No answer (helper
    /// restarting, XPC error) is not evidence of anything, so it must not show the guide.
    nonisolated static func needsFullDiskAccess(helperAnswer: Bool?) -> Bool {
        helperAnswer == false
    }

    /// Instant fast-path startup pipeline (<30ms when satisfied):
    /// 1. Helper Status -> 2. Live FDA Verification -> 3. Drive Discovery. The guest is not checked
    /// here: the first mount unpacks the bundled one.
    private func executeStartupHealthPipeline() async {
        guard helperInstaller.state == .installed else { return }
        guard !isExecutingStartupPipeline else { return }
        isExecutingStartupPipeline = true
        defer { isExecutingStartupPipeline = false }

        showFDAPrompt = Self.needsFullDiskAccess(helperAnswer: try? await helperClient.checkFDA())

        // Drive discovery & mount table reconciliation
        await mountController.reconcile(knownDrives: driveScanner.drives)
    }

    private var mainContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            header

            // `ui/prototype.html`'s dirty-journal warning banner sits directly under the header,
            // above the drive row (comp lines 572-581) — was previously rendered after
            // Speed/Security instead, `DirtyBanner.isVisible` still gates it so it's a no-op
            // outside `.mountedReadOnlyDirty`.
            if let mounted = mountController.mountedDrive {
                DirtyBannerView(appState: appState, remountController: remountController, drive: mounted)
            }

            Divider()

            // Mounted drives — one DriveRow per drive, each with its own Unmount pill. Scales to
            // the number of drives anylinuxfs is exporting (one microVM per mount, mixed NTFS+ext).
            if !mountController.mountedDrives.isEmpty {
                ForEach(mountController.mountedDrives) { entry in
                    DriveRow(
                        drive: entry.drive,
                        isMounted: true,
                        isDirty: entry.isDirty,
                        onUnmount: { Task { await mountController.unmount(driveID: entry.id) } },
                        onMountAnyway: { remountController.requestRemount() }
                    )
                }
            }

            // Before anything is mounted: the detected drives are the primary list, not "other" —
            // nothing is primary yet, so no "Other available" section header. Each row is a
            // mountable DriveRow, with a Refresh pill (icon + "Refresh" text, same shape as the
            // no-drives empty-state Refresh) above the list so the user can re-scan before mounting.
            if mountController.mountedDrives.isEmpty && !driveScanner.drives.isEmpty {
                HStack(spacing: 6) {
                    Spacer()
                    Button {
                        Task { await refreshAll() }
                    } label: {
                        HStack(spacing: 6) {
                            RefreshGlyph()
                            Text("Refresh")
                        }
                    }
                    .buttonStyle(.glassNeutral(colorScheme: colorScheme))
                }
                ForEach(driveScanner.drives) { drive in
                    DriveRow(
                        drive: drive,
                        isMounted: false,
                        onMount: { mountDrive(drive) }
                    )
                }
            }

            // Mounted: the "Other available devices" header + small Refresh button render below the
            // mounted list, above SecurityIndicators — and STAY rendered even when no unmounted
            // drive is currently listed, so the Refresh button stays available to re-scan for newly
            // connected drives. The per-drive rows render only when an unmounted drive is detected.
            if OtherAvailableSection.shouldRender(isMounted: !mountController.mountedDrives.isEmpty) {
                Divider()
                HStack(spacing: 6) {
                    Text(OtherAvailableCopy.label)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        Task { await refreshAll() }
                    } label: {
                        RefreshGlyph()
                    }
                    .buttonStyle(.glassIcon(colorScheme: colorScheme))
                }
                if OtherAvailableSection.rowsRender(availableCount: otherAvailableDrives.count) {
                    ForEach(otherAvailableDrives) { drive in
                        DriveRow(
                            drive: drive,
                            isMounted: false,
                            onMount: { mountDrive(drive) }
                        )
                    }
                }
            }

            if mountController.mountedDrives.isEmpty && driveScanner.drives.isEmpty {
                emptyState
            }

            if !mountController.mountedDrives.isEmpty {
                Divider()
                if securityPresentation.isVisible {
                    let rows = SecurityIndicatorsModel.aggregate(
                        mountController.mountedDrives,
                        loading: mountController.securityLoadingIDs
                    )
                    SecurityIndicatorsView(
                        isolatedNetwork: rows.networkIsolated,
                        pfRulesLoaded: rows.pfRulesLoaded,
                        onHide: { securityPresentation.hide() }
                    )
                } else {
                    HiddenSecurityIndicatorsView {
                        securityPresentation.show()
                    }
                }
            }

            if let errorMessage = mountController.errorMessage ?? remountController.errorMessage, errorMessage != "FDA_REQUIRED" {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(Color.ntfsRed)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if let warning = mountController.reconciliationWarning {
                Text(warning).font(.caption).foregroundStyle(Color.ntfsYellow)
            }

            if diagnosePresentation.isVisible {
                DiagnosePanel(runner: diagnoseRunner, mountState: appState.state) {
                    diagnosePresentation.hide()
                }
            }

            Divider()
            footer
        }
        .padding(12)
        // Never shorter than the unlock card, so the card is never cut off.
        .frame(width: PanelMetrics.width)
        .frame(minHeight: isAskingForBitLockerKey ? BitLockerUnlockCard.minimumPageHeight : nil, alignment: .top)
        // Natural height: the menu-bar panel sizes itself to exactly this.
        .fixedSize(horizontal: false, vertical: true)
        // Drives appearing, mounting and unmounting move into place instead of jumping.
        .animation(PanelMotion.pageChange, value: mountController.mountedDriveIDs)
        .animation(PanelMotion.pageChange, value: driveScanner.drives.map(\.identifier))
        .animation(PanelMotion.pageChange, value: bitLockerDrive?.identifier ?? mountController.credentialRequiredDeviceID)
        // Credential UI floats over the page instead of growing it.
        .overlay {
            bitLockerUnlockOverlay
        }
    }

    /// `ui/prototype.html`'s popover header (icon-box + title/subtitle + status dot) appears in
    /// every state shown in the comp (mounted lines 113-129, idle 462-477, dirty 555-570) — was
    /// previously just a bare "ntfsmac" headline with no icon, subtitle, or dot at all.
    private var header: some View {
        let style = StatusIcon.style(for: appState.state)
        return HStack(spacing: 9) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(style.color.opacity(0.14))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(style.color.opacity(0.28)))
                DriveHeaderGlyph(color: style.color)
            }
            .frame(width: 28, height: 28)

            VStack(alignment: .leading, spacing: 1) {
                Text("ntfsmac").font(.system(size: 13, weight: .semibold))
                Text(headerSubtitle).font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Spacer()
            HeaderStatusDot(color: style.color, isPulsing: appState.state != .idle && appState.state != .error)
                .help(TooltipCopy.status(for: appState.state))
        }
    }

    private var isAskingForBitLockerKey: Bool {
        bitLockerDrive != nil || mountController.credentialRequiredDeviceID != nil
    }

    /// Drives the scanner sees that aren't currently mounted — the "Other available" section.
    private var otherAvailableDrives: [Drive] {
        driveScanner.drives.filter { !mountController.mountedDriveIDs.contains($0.id) }
    }

    /// Mount an unmounted drive r/w at its default mount point. Shared by the idle primary list
    /// and the mounted "Other available devices" section — both offer the same per-row Mount action.
    private func mountDrive(_ drive: Drive) {
        if drive.fsType.caseInsensitiveCompare("BitLocker") == .orderedSame {
            bitLockerRecoveryKey = ""
            bitLockerDrive = drive
        } else {
            Task {
                driveScanner.stopPolling()
                await mountController.mount(drive, mountPoint: nil, readOnly: false)
                driveScanner.startPolling()
            }
        }
    }

    @ViewBuilder
    private var bitLockerUnlockOverlay: some View {
        if let drive = bitLockerDrive ?? driveScanner.drives.first(where: { $0.identifier == mountController.credentialRequiredDeviceID }) {
            ZStack {
                // Dims the page; clicks on it do nothing, so a stray click can't cancel the unlock.
                Color.black.opacity(colorScheme == .dark ? 0.32 : 0.16)
                    .contentShape(Rectangle())
                    .onTapGesture {}
                BitLockerUnlockCard(
                    drive: drive,
                    key: $bitLockerRecoveryKey,
                    error: mountController.credentialError,
                    focus: $bitLockerFieldFocused,
                    onCancel: {
                        bitLockerRecoveryKey = ""
                        bitLockerDrive = nil
                        mountController.dismissCredentialRequest()
                    },
                    onUnlock: {
                        let key = bitLockerRecoveryKey.trimmingCharacters(in: .whitespacesAndNewlines)
                        bitLockerRecoveryKey = ""
                        bitLockerDrive = nil
                        Task {
                            driveScanner.stopPolling()
                            await mountController.mount(drive, mountPoint: nil, readOnly: false, recoveryKey: key)
                            driveScanner.startPolling()
                        }
                    }
                )
                .transition(.scale(scale: 0.94).combined(with: .opacity))
            }
            // Same corners as the panel, so the dimming never pokes past its rounded edge.
            .clipShape(RoundedRectangle(cornerRadius: PanelMetrics.cornerRadius, style: .continuous))
            .transition(.opacity)
        }
    }

    private func refreshAll() async {
        await driveScanner.refresh()
        await mountController.reconcile(knownDrives: driveScanner.drives)
    }

    private var headerSubtitle: String {
        switch appState.state {
        case .idle:
            driveScanner.drives.isEmpty ? "No drives found" : "\(driveScanner.drives.count) drive(s) detected"
        case .mounting: "Mounting…"
        case .mountedReadWrite: "Mounted read/write"
        case .mountedReadOnly, .mountedReadOnlyDirty: "Mounted read-only"
        case .mountedUnknown: "Mount state needs verification"
        case .error: "Error"
        }
    }

    /// `ui/prototype.html`'s idle empty-state block (comp lines 481-499) — icon + copy + Refresh
    /// pill. Previously missing entirely: `DriveListView` used to render its own plain-text
    /// fallback, but that was dropped when the liquid-glass `DriveRow` rewrite landed, leaving
    /// idle-with-nothing-detected showing nothing above the footer.
    private var emptyState: some View {
        VStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.secondary.opacity(0.08))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.secondary.opacity(0.12)))
                DriveGlyphEmpty(color: .secondary)
            }
            .frame(width: 44, height: 44)

            VStack(spacing: 4) {
                Text(EmptyStateCopy.title).font(.system(size: 12.5, weight: .medium)).foregroundStyle(.secondary)
                Text(EmptyStateCopy.subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary.opacity(0.7))
                    .multilineTextAlignment(.center)
            }

            Button {
                Task { await refreshAll() }
            } label: {
                HStack(spacing: 6) {
                    RefreshGlyph()
                    Text("Refresh")
                }
            }
            .buttonStyle(.glassNeutral(colorScheme: colorScheme))
            .help(TooltipCopy.text(for: .refresh))
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
    }

    /// `ui/prototype.html`'s footer (comp lines 230-238/504-513/617-626): exactly
    /// `[gear][Diagnose (flex:1)][Quit]` in every non-error state — no Refresh slot here at all
    /// (`DriveScanner` already polls every 5s; the on-demand Refresh pill lives in `emptyState`
    /// only, per GUI-PLAN.md's "Popover — idle" table). Previously this had a 4th SF-Symbol
    /// refresh button in the wrong position, plus SF Symbols instead of the comp's literal glyphs.
    private var footer: some View {
        HStack(spacing: 5) {
            Button {
                navigation.showSettings()
            } label: {
                SettingsGearGlyph(color: .secondary)
            }
            .buttonStyle(.glassIcon(colorScheme: colorScheme))
            .accessibilityLabel("Open Settings")
            .help(TooltipCopy.text(for: .settings))

            Button {
                let mode = DiagnoseActionMode.resolve(
                    commandPressed: NSEvent.modifierFlags.contains(.command)
                )
                diagnosePresentation.show()
                Task {
                    switch mode {
                    case .summary:
                        await diagnoseRunner.run()
                    case .developerJSONExport:
                        if let document = await diagnoseRunner.runForDeveloperExport() {
                            DeveloperDiagnoseSavePanel.present(document: document)
                        }
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    DiagnoseGlyph()
                    Text("Diagnose")
                }
                .frame(maxWidth: .infinity)
                .frame(height: 28)
            }
            .buttonStyle(.glassFooter(colorScheme: colorScheme))
            .disabled(diagnoseRunner.isRunning)
            .help(TooltipCopy.text(for: .diagnose))

            Button {
                quit()
            } label: {
                Text(quitSequence.isQuitting ? "Quitting" : "Quit").frame(height: 28)
            }
            .buttonStyle(.glassFooter(colorScheme: colorScheme))
            .disabled(quitSequence.isQuitting)
            .help(TooltipCopy.text(for: .quit))
        }
    }

    // ponytail: throughputMonitor is retained in the init signature (not removed) because
    // dropping it cascades to Package.swift's NtfsmacGUI sources list + ThroughputTests + the
    // app wiring in NtfsmacApp. The Combined speed section it fed was removed per the multi-mount
    // rework; the ThroughputMonitor subsystem is now unused UI-side. Upgrade path: remove the
    // subsystem in one go (Package.swift source + ThroughputTests + this property + init param +
    // NtfsmacApp StateObject + renderPopover helper).

    /// GUI-PLAN.md "Popover — idle": "Quit | Exit app, tear down network state". Clean shutdown
    /// per the maintainer's decision: unmount every active drive → teardown pf/route → ask the
    /// privileged helper to `exit(0)` itself (it's a root launchd on-demand Mach service that
    /// Activity Monitor can't kill without sudo, so it must exit via XPC) → terminate the app.
    /// Best-effort throughout — every step is `try?` so a slow/failed unmount or a helper that's
    /// already gone never blocks quitting. The mount does NOT survive a GUI restart by design.
    private func quit() {
        quitSequence.start {
            // One approval for every mounted drive; the helper reconciles sessions in the same call.
            await mountController.unmount()
            _ = try? await helperClient.exitHelper()
            NSApp.terminate(nil)
        }
    }
}

/// Quit runs once: unmounting waits on a password sheet and the VM's shutdown, and a second
/// click in that time would ask for the password again.
@MainActor
final class QuitSequence: ObservableObject {
    @Published private(set) var isQuitting = false

    func start(_ steps: @escaping @MainActor () async -> Void) {
        guard !isQuitting else { return }
        isQuitting = true
        Task { await steps() }
    }
}

enum FDAPromptCopy {
    static let helperServiceName = "com.khr898.ntfsmac.helper"
    static let helperPath = "/Library/PrivilegedHelperTools/\(helperServiceName)"
    static let settingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!
    static let instructions = "In Full Disk Access, turn on \(helperServiceName) (it may have a plain icon). Not in the list? Click Show Helper in Finder and drag it in."
}

/// A modal prompt guiding the user to grant Full Disk Access to the privileged helper daemon.
struct FDAPromptView: View {
    let onOpenSettings: () -> Void
    var onRevealHelper: () -> Void = {}
    let onCancel: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 16) {
            HStack(spacing: 12) {
                ZStack {
                    Circle()
                        .fill(Color.ntfsYellow.opacity(0.14))
                        .overlay(Circle().strokeBorder(Color.ntfsYellow.opacity(0.3)))
                        .frame(width: 40, height: 40)
                    Image(systemName: "lock.shield.fill")
                        .font(.system(size: 18))
                        .foregroundStyle(Color.ntfsYellow)
                }
                
                VStack(alignment: .leading, spacing: 2) {
                    Text("Full Disk Access Required")
                        .font(.system(size: 14, weight: .semibold))
                    Text("ntfsmac needs permission to mount drives.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            
            Text(FDAPromptCopy.instructions)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            
            VStack(spacing: 6) {
                Button {
                    onOpenSettings()
                } label: {
                    Text("Open Full Disk Access Settings").frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassPrimary())

                HStack(spacing: 6) {
                    Button {
                        onRevealHelper()
                    } label: {
                        Text("Show Helper in Finder").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glassNeutral(colorScheme: colorScheme))

                    Button("Not Now") {
                        onCancel()
                    }
                    .buttonStyle(.glassNeutral(colorScheme: colorScheme))
                }
            }
        }
        .padding(20)
        .frame(width: PanelMetrics.width)
    }
}

/// Asks for a BitLocker password or recovery key, on top of the page. The key lives only in the
/// caller's state, is cleared the moment Unlock or Cancel is pressed (or the panel closes), and
/// travels to the helper over XPC, which hands it to the CLI on stdin, never in arguments.
struct BitLockerUnlockCard: View {
    /// Shortest page that still fits the card with its error line and a margin around it.
    static let minimumPageHeight: CGFloat = 250

    let drive: Drive
    @Binding var key: String
    let error: String?
    var focus: FocusState<Bool>.Binding?
    let onCancel: () -> Void
    let onUnlock: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    init(
        drive: Drive, key: Binding<String>, error: String?, focus: FocusState<Bool>.Binding? = nil,
        onCancel: @escaping () -> Void, onUnlock: @escaping () -> Void
    ) {
        self.drive = drive
        _key = key
        self.error = error
        self.focus = focus
        self.onCancel = onCancel
        self.onUnlock = onUnlock
    }

    private var canUnlock: Bool {
        !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 30, height: 30)
                    .background(Circle().fill(Color.accentColor.opacity(0.14)))
                VStack(alignment: .leading, spacing: 1) {
                    Text("Unlock \(drive.label.isEmpty ? drive.identifier : drive.label)")
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text("BitLocker · /dev/\(drive.identifier)")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                field
                if let error {
                    Label(error, systemImage: "exclamationmark.circle.fill")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Color.ntfsRed)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }

            HStack(spacing: 8) {
                Button("Cancel", action: onCancel)
                    .buttonStyle(.glassNeutral(colorScheme: colorScheme))
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Unlock & Mount", action: onUnlock)
                    .buttonStyle(.glassPrimary())
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canUnlock)
            }
        }
        .padding(16)
        .frame(width: PanelMetrics.width - 40)
        .background(.regularMaterial, in: shape)
        .overlay(shape.strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.18 : 0.12), lineWidth: 0.5))
        .shadow(color: .black.opacity(colorScheme == .dark ? 0.45 : 0.2), radius: 18, y: 8)
        .animation(.easeOut(duration: 0.18), value: error)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Unlock BitLocker drive")
    }

    @ViewBuilder
    private var field: some View {
        let secure = SecureField("Password or recovery key", text: $key)
            .textFieldStyle(.roundedBorder)
            .onSubmit { if canUnlock { onUnlock() } }
        if let focus {
            secure.focused(focus).onAppear { focus.wrappedValue = true }
        } else {
            secure
        }
    }
}
