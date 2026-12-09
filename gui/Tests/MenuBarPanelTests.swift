import AppKit
import SwiftUI
import Testing
@testable import NtfsmacGUI

// The menu-bar panel is ntfsmac's own window (not MenuBarExtra), so where it sits, how big it is,
// and that every page shares one width are ours to guarantee.

private let screen = CGRect(x: 0, y: 0, width: 1512, height: 944)
private let visible = CGRect(x: 0, y: 0, width: 1512, height: 907) // below a 37pt menu bar

@Test func panelHangsJustBelowItsMenuBarItemCentredOnIt() {
    let item = CGRect(x: 1100, y: 907, width: 36, height: 37)
    let frame = PanelGeometry.frame(contentSize: CGSize(width: 320, height: 400), below: item, visibleFrame: visible)

    #expect(frame.size == CGSize(width: 320, height: 400))
    #expect(frame.maxY == visible.maxY - PanelGeometry.gap)
    #expect(frame.midX == item.midX)
}

@Test func panelNeverRunsOffTheRightEdge() {
    let item = CGRect(x: 1480, y: 907, width: 30, height: 37)
    let frame = PanelGeometry.frame(contentSize: CGSize(width: 320, height: 200), below: item, visibleFrame: visible)

    #expect(frame.maxX == visible.maxX - PanelGeometry.screenMargin)
}

@Test func panelNeverRunsOffTheLeftEdge() {
    let item = CGRect(x: 4, y: 907, width: 30, height: 37)
    let frame = PanelGeometry.frame(contentSize: CGSize(width: 320, height: 200), below: item, visibleFrame: visible)

    #expect(frame.minX == visible.minX + PanelGeometry.screenMargin)
}

@Test func aTallPageIsCappedToTheScreenAndKeepsItsTopEdge() {
    let item = CGRect(x: 700, y: 907, width: 30, height: 37)
    let frame = PanelGeometry.frame(contentSize: CGSize(width: 320, height: 5_000), below: item, visibleFrame: visible)

    #expect(frame.maxY == visible.maxY - PanelGeometry.gap)
    #expect(frame.minY == visible.minY + PanelGeometry.screenMargin)
}

@Test func resizingKeepsTheTopEdgeWhereItWas() {
    let current = CGRect(x: 900, y: 500, width: 320, height: 400)
    let resized = PanelGeometry.resized(current, to: CGSize(width: 320, height: 250), visibleFrame: visible)

    #expect(resized.maxY == current.maxY)
    #expect(resized.minX == current.minX)
    #expect(resized.height == 250)
}

private final class NoSystemHelperService: HelperInstallService {
    func isInstalled(label: String) -> Bool { true }
    func bless(label: String) -> HelperInstallOutcome { .installed }
}

private struct NoSystemLoginService: LaunchAtLoginService {
    func setEnabled(_ enabled: Bool) throws {}
}

// Regression: pages were 300, 320 and 340pt wide, so moving between them resized the menu-bar
// window under the user and left the old, larger frame floating behind the new page.
@MainActor
@Test func everyPanelPageIsTheSameWidth() async throws {
    let settings = Settings(defaults: UserDefaults(suiteName: "panel-width-\(UUID().uuidString)")!, loginService: NoSystemLoginService())
    let installer = HelperInstaller(service: NoSystemHelperService())
    let checker = CLIInstallChecker(candidatePaths: [], anylinuxfsPaths: [])
    let stager = CLIAutoStager(checker: checker)

    let pages: [(String, AnyView)] = [
        ("settings", AnyView(PreferencesView(settings: settings, installer: installer, uninstaller: HelperUninstaller(), onBack: {}))),
        ("setup", AnyView(CLIMissingView(checker: checker, stager: stager, onOpenSettings: {}, onQuit: {}))),
        ("full disk access", AnyView(FDAPromptView(onOpenSettings: {}, onCancel: {}))),
        ("first run", AnyView(FirstRunView(installer: installer, diagnoseRunner: DiagnoseRunner(), onOpenSettings: {}, onQuit: {}))),
    ]
    for (name, page) in pages {
        let renderer = ImageRenderer(content: page)
        let width = try #require(renderer.nsImage).size.width
        #expect(width == PanelMetrics.width, "\(name) page is \(width)pt wide")
    }
}

// Regression: setup showed the helper's raw "rejected: not authorized for install".
@MainActor
@Test func aRefusedApprovalReadsAsPlainLanguage() {
    let message = MountController.describe(HelperClientError.helper("rejected: not authorized for install"))
    #expect(!message.contains("rejected:"))
    #expect(message.contains("Retry"))
}

// Regression: footer-style buttons had no vertical padding and rendered as a thin strip.
@MainActor
@Test func everyPillButtonIsTallEnoughToRead() throws {
    for scheme in [ColorScheme.light, .dark] {
        let styles: [GlassPillButtonStyle] = [.glassFooter(colorScheme: scheme), .glassNeutral(colorScheme: scheme)]
        for style in styles {
            let renderer = ImageRenderer(content: Button("Copy details") {}.buttonStyle(style))
            let height = try #require(renderer.nsImage).size.height
            #expect(height >= GlassPillButtonStyle.minimumHeight, "button is \(height)pt tall")
        }
    }
}

// Regression: the setup error page had its own "Settings…" button next to the footer gear.
@Test func theSetupErrorOffersEachActionOnce() {
    #expect(CLIMissingView.failedActions == ["Retry", "Copy details"])
}

// Regression: the glass was painted by SwiftUI inside a square window, so a translucent square
// corner showed behind the rounded glass. The window's own background is now the material.
@MainActor
@Test func thePanelBackgroundIsTheRoundedSystemMaterial() throws {
    let page = NSView()
    let background = PanelBackground.make(around: page)
    if #available(macOS 26, *) {
        let glass = try #require(background.subviews.first as? NSGlassEffectView)
        #expect(glass.cornerRadius == PanelMetrics.cornerRadius)
        #expect(glass.contentView === page)
    }
}

// Regression: the window server shapes a borderless window's shadow from what it draws, and the
// glass fills its square bounds underneath its rounded look, so the shadow showed square corners.
// The window's content is clipped to the rounded shape, leaving the corners truly empty.
@MainActor
@Test func onTahoeThePanelContentIsClippedToItsRoundedCorners() throws {
    guard #available(macOS 26, *) else { return }
    let background = PanelBackground.make(around: NSView())
    let layer = try #require(background.layer)
    #expect(background.wantsLayer)
    #expect(layer.masksToBounds)
    #expect(layer.cornerRadius == PanelMetrics.cornerRadius)
    #expect(layer.cornerCurve == .continuous)
}

@MainActor
@Test func beforeTahoeThePanelIsMaskedToRoundedCorners() throws {
    let page = NSView()
    let effect = PanelBackground.makeVisualEffect(around: page)
    #expect(effect.material == .popover)
    #expect(effect.state == .active)
    let mask = try #require(effect.maskImage)
    #expect(mask.capInsets.top >= PanelMetrics.cornerRadius)
    #expect(page.isDescendant(of: effect))
}

// One value decides the page, so a change of page is one animated transition, in this order.
@Test func thePageFollowsSetupStateInPriorityOrder() {
    #expect(PopoverPage.resolve(showingSettings: true, needsFullDiskAccess: true, helperInstalled: false, runtimeInstalled: false) == .settings)
    #expect(PopoverPage.resolve(showingSettings: false, needsFullDiskAccess: true, helperInstalled: true, runtimeInstalled: false) == .fullDiskAccess)
    #expect(PopoverPage.resolve(showingSettings: false, needsFullDiskAccess: false, helperInstalled: false, runtimeInstalled: false) == .installHelper)
    #expect(PopoverPage.resolve(showingSettings: false, needsFullDiskAccess: false, helperInstalled: true, runtimeInstalled: false) == .finishSetup)
    #expect(PopoverPage.resolve(showingSettings: false, needsFullDiskAccess: false, helperInstalled: true, runtimeInstalled: true) == .drives)
}

// Regression: pressing a button gave no visible response on macOS 26, where the glass's own
// press effect never fires inside a panel that doesn't activate the app.
@Test func aPressedButtonVisiblyRespondsOnEveryMacOS() {
    #expect(GlassPillButtonStyle.pressedScale < 1)
}

// Regression: Copy details copied silently, leaving the user unsure anything happened.
@Test func copyingDetailsConfirmsItself() {
    #expect(CLIMissingView.copyLabel(justCopied: false) == "Copy details")
    #expect(CLIMissingView.copyLabel(justCopied: true) == "Copied")
}

// Regression: a long volume name wrapped onto two lines and stretched its row.
@MainActor
@Test func aLongDriveNameStaysOnOneLine() throws {
    func height(_ label: String) throws -> CGFloat {
        let drive = Drive(identifier: "disk5s1", fsType: "ntfs", label: label, size: "2.0 TB")
        let row = DriveRow(drive: drive, isMounted: true, onUnmount: {}).frame(width: PanelMetrics.width - 24)
        return try #require(ImageRenderer(content: row).nsImage).size.height
    }
    #expect(try height("Backup Archive 2024 With A Very Long Volume Name") == height("Backup"))
}

// Regression: a failed or unanswered check (helper restarting, XPC error) showed the Full Disk
// Access guide as if access were missing. Only the helper's definite "no" should.
@Test func onlyADefiniteNoShowsTheFullDiskAccessGuide() {
    #expect(PopoverContentView.needsFullDiskAccess(helperAnswer: false) == true)
    #expect(PopoverContentView.needsFullDiskAccess(helperAnswer: true) == false)
    #expect(PopoverContentView.needsFullDiskAccess(helperAnswer: nil) == false)
}

// Regression: clear glass let a bright wallpaper wash out the text (dark-mode grey text on a pink
// backdrop). The glass carries a theme-following tint so text keeps contrast on any wallpaper.
@MainActor
@Test func theGlassTintFollowsTheSystemTheme() throws {
    guard #available(macOS 26, *) else { return }
    let glass = try #require(PanelBackground.make(around: NSView()).subviews.first as? NSGlassEffectView)
    let tint = try #require(glass.tintColor)
    func brightness(_ name: NSAppearance.Name) -> CGFloat {
        var value: CGFloat = 0
        NSAppearance(named: name)!.performAsCurrentDrawingAppearance {
            value = tint.usingColorSpace(.deviceRGB)!.brightnessComponent
        }
        return value
    }
    #expect(brightness(.darkAqua) < brightness(.aqua))
}

// The unlock card sits on top of the page; the page is never shorter than the card, so the card
// is never cut off, even with the longest message showing.
@MainActor
@Test func theUnlockCardAlwaysFitsInsideThePanel() throws {
    let drive = Drive(identifier: "disk7s1", fsType: "BitLocker", label: "Secret Drive With A Long Name", size: "128.0 GB")
    let card = BitLockerUnlockCard(drive: drive, key: .constant(""), error: "Wrong password or recovery key.", onCancel: {}, onUnlock: {})
    let size = try #require(ImageRenderer(content: card).nsImage).size
    #expect(size.height + 24 <= BitLockerUnlockCard.minimumPageHeight)
    #expect(size.width < PanelMetrics.width)
}

@MainActor
@Test func theUnlockCardShowsItsErrorOnlyAfterAWrongKey() throws {
    let drive = Drive(identifier: "disk7s1", fsType: "BitLocker", label: "Secret", size: "128.0 GB")
    func height(_ error: String?) throws -> CGFloat {
        let card = BitLockerUnlockCard(drive: drive, key: .constant(""), error: error, onCancel: {}, onUnlock: {})
        return try #require(ImageRenderer(content: card).nsImage).size.height
    }
    #expect(try height("Wrong password or recovery key.") > height(nil))
}

// Regression: the Settings gear (icon style) and the Hide/Show text buttons had no press or
// hover response. Every custom button style now shares the same feedback.
@Test func everyCustomButtonStyleSharesThePressFeedback() {
    #expect(GlassIconButtonStyle.pressedScale == GlassPillButtonStyle.pressedScale)
    #expect(TextLinkButtonStyle.pressedScale == GlassPillButtonStyle.pressedScale)
}

// Regression: buttons read "Reinstall…", "Uninstall…", "Install Helper…", "Login Items…".
// Button labels carry no trailing dots; progress text ("Mounting…") keeps them.
@MainActor
@Test func buttonLabelsHaveNoTrailingDots() throws {
    let gui = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    let labels = ["Reinstall…", "Uninstall…", "Install Helper…", "Login Items…"]
    for folder in ["Views", "Preferences"] {
        let dir = gui.appendingPathComponent(folder)
        for name in try FileManager.default.contentsOfDirectory(atPath: dir.path) where name.hasSuffix(".swift") {
            let source = try String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)
            for label in labels {
                #expect(!source.contains("Button(\"\(label)\"") && !source.contains("Text(\"\(label)\")"),
                        "\(folder)/\(name) still shows \(label)")
            }
        }
    }
    #expect(!CLIAutoStager.unreachableHelperReason.contains("…"))
}

// Diagnose had no way to copy what it shows (only ⌘-click to save JSON). Copy gives plain text a
// user can paste into an issue: one line per row, with problems marked.
@Test func diagnoseCopiesItsRowsAsPlainText() {
    let rows = [
        DiagnoseSummaryRow(id: "a", label: "Helper", value: "Installed", status: .healthy, explanation: ""),
        DiagnoseSummaryRow(id: "b", label: "Alpine runtime", value: "Needs safe reinitialization", status: .warning, explanation: ""),
        DiagnoseSummaryRow(id: "c", label: "Bridge", value: "Down", status: .unavailable, explanation: ""),
    ]
    #expect(DiagnoseSummary.copyText(rows: rows) == """
        ntfsmac diagnostics
        Helper: Installed
        [warning] Alpine runtime: Needs safe reinitialization
        [unavailable] Bridge: Down
        """)
    #expect(DiagnosePanel.copyLabel(justCopied: false) == "Copy")
    #expect(DiagnosePanel.copyLabel(justCopied: true) == "Copied")
}

// Quit unmounts behind a password sheet and can take ~20s; a second click must not ask again.
@MainActor
@Test func quittingTwiceAsksForApprovalOnce() async {
    let quit = QuitSequence()
    var runs = 0
    let release = AsyncStream<Void>.makeStream()
    let steps: @MainActor () async -> Void = {
        runs += 1
        for await _ in release.stream { break }
    }
    quit.start(steps)
    await Task.yield()
    #expect(quit.isQuitting)
    quit.start(steps)
    await Task.yield()
    #expect(runs == 1)
    release.continuation.yield()
}

// Clicking into the panel made the page the first responder, and AppKit drew its focus ring:
// a thin square frame at the window's edge, outside the rounded glass.
@MainActor
@Test func thePanelPageNeverDrawsAFocusRing() {
    let page = PanelHostingView(rootView: AnyView(Text("page")))
    #expect(page.focusRingType == .none)
}
