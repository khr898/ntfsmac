import AppKit
import HelperShared
import SwiftUI

/// Shown whenever `CLIInstallChecker.isInstalled` is false — reuses `ui/prototype.html`'s
/// "Error — Helper Missing" visual language (comp lines 636-711: red triangle header, tinted
/// content box, primary action button, footer) for a sibling condition the comp doesn't
/// explicitly draw. This is always transient, self-fixing state, never a "go do something in
/// Terminal" dead end — `CLIAutoStager` already ran (or is about to, via `NtfsmacApp`'s
/// `.task(id: helperInstaller.state)`) the bundled `install.sh` as the already-root privileged
/// helper the moment it installed (`build/package-app.sh` bundles the full CLI/vendored tree into
/// `Contents/Resources/cli-src/` — nothing is staged separately, no tap, no Homebrew). If that
/// automatic attempt failed, the primary action retries the exact same in-app path
/// (`CLIAutoStager.retry()`) and surfaces why it failed — never a CLI/Terminal instruction, since
/// installing the helper is meant to set up the whole backend by itself.
public struct CLIMissingView: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject public var checker: CLIInstallChecker
    @ObservedObject public var stager: CLIAutoStager
    public let onOpenSettings: () -> Void
    public let onQuit: () -> Void

    public init(
        checker: CLIInstallChecker,
        stager: CLIAutoStager,
        onOpenSettings: @escaping () -> Void,
        onQuit: @escaping () -> Void
    ) {
        self.checker = checker
        self.stager = stager
        self.onOpenSettings = onOpenSettings
        self.onQuit = onQuit
    }

    public init(checker: CLIInstallChecker, stager: CLIAutoStager, onQuit: @escaping () -> Void) {
        self.init(checker: checker, stager: stager, onOpenSettings: {}, onQuit: onQuit)
    }

    @State private var idleGraceElapsed = false

    /// How long an `.idle` stager may show the spinner after this view appears before it's
    /// treated as "setup never started" and offered as a Retry instead.
    static let idleGraceNanoseconds: UInt64 = 2_000_000_000

    public enum Presentation: Equatable, Sendable {
        case settingUp
        case failed(reason: String)
    }

    /// Spinner only while a staging call is actually in flight (or briefly while idle, before the
    /// first attempt has had a chance to start). Every other phase shows a reason + Retry, so the
    /// view can never spin forever (issue #29). This view is only on screen while the CLI is
    /// missing, so `.succeeded` here is itself a failure: install reported success, nothing landed.
    public nonisolated static func presentation(for phase: CLIStagingPhase, idleGraceElapsed: Bool) -> Presentation {
        switch phase {
        case .staging:
            return .settingUp
        case .idle:
            return idleGraceElapsed
                ? .failed(reason: "Setup didn't start. Press Retry to run it now.")
                : .settingUp
        case .succeeded:
            return .failed(reason: "Setup reported success, but the command-line tools weren't found in \(installPrefix). Press Retry to run it again.")
        case .failed(let reason):
            return .failed(reason: reason)
        }
    }

    /// The failed page's own buttons. Settings is the footer gear, not repeated here.
    static let failedActions = ["Retry", "Copy details"]

    /// The copy button says "Copied" for a moment after copying, so the click visibly did something.
    static func copyLabel(justCopied: Bool) -> String {
        justCopied ? "Copied" : failedActions[1]
    }

    @State private var justCopied = false

    private var presentation: Presentation {
        Self.presentation(for: stager.phase, idleGraceElapsed: idleGraceElapsed)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if case .failed(let reason) = presentation {
                failedContent(reason: reason)
            } else {
                HStack(spacing: 9) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.accentColor.opacity(0.12))
                            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.accentColor.opacity(0.24)))
                        ProgressView()
                            .controlSize(.small)
                    }
                    .frame(width: 28, height: 28)

                    VStack(alignment: .leading, spacing: 1) {
                        Text("ntfsmac").font(.system(size: 13, weight: .semibold))
                        Text("Finishing setup…").font(.system(size: 11)).foregroundStyle(Color.accentColor)
                    }
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.top, 12)
                .padding(.bottom, 10)

                VStack(spacing: 12) {
                    ProgressView()
                        .controlSize(.regular)
                    VStack(spacing: 4) {
                        Text("Installing ntfsmac's drive engine…")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(.secondary)
                        Text("macOS asks for your password once to finish. Nothing is downloaded.")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary.opacity(0.7))
                            .multilineTextAlignment(.center)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
                .padding(.horizontal, 10)
            }

            Divider().padding(.horizontal, 14)

            HStack(spacing: 5) {
                Button {
                    onOpenSettings()
                } label: {
                    SettingsGearGlyph(color: colorScheme == .dark ? .white.opacity(0.52) : .black.opacity(0.45))
                }
                .buttonStyle(.glassIcon(colorScheme: colorScheme))
                Spacer()
                Button("Quit", action: onQuit)
                    .buttonStyle(.glassFooter(colorScheme: colorScheme, foregroundOpacity: 0.42))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
        }
        .frame(width: PanelMetrics.width)
        .fixedSize(horizontal: false, vertical: true)
        // `stageIfNeeded()` is idempotent (guarded by `didAttempt`) — safe to call again here in
        // case this view renders before `NtfsmacApp`'s own `.task(id: helperInstaller.state)`
        // attempt has run or landed.
        .task {
            await stager.stageIfNeeded()
            checker.check()
        }
        // Bounded idle spinner: if nothing has started staging within the grace period, try
        // once (no-op when already attempted) and let `presentation` fall through to Retry.
        .task {
            try? await Task.sleep(nanoseconds: Self.idleGraceNanoseconds)
            idleGraceElapsed = true
            if stager.phase == .idle {
                await stager.stageIfNeeded()
                checker.check()
            }
        }
    }

    @ViewBuilder
    private func failedContent(reason: String) -> some View {
        HStack(spacing: 9) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.ntfsRed.opacity(0.14))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.ntfsRed.opacity(0.28)))
                ErrorTriangleGlyph(color: .ntfsRed)
            }
            .frame(width: 28, height: 28)

            VStack(alignment: .leading, spacing: 1) {
                Text("ntfsmac").font(.system(size: 13, weight: .semibold))
                Text("Setup required").font(.system(size: 11)).foregroundStyle(Color.ntfsRed.opacity(0.75))
            }
            Spacer()
            Circle().fill(Color.ntfsRed).frame(width: 9, height: 9)
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 10)

        VStack(alignment: .leading, spacing: 5) {
            Text("Couldn't finish setup")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(Color.ntfsRed.opacity(0.95))
            // Selectable so it can go straight into a bug report; scrolls past ~6 lines.
            ScrollView {
                Text(reason)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 84)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.ntfsRed.opacity(0.09)))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.ntfsRed.opacity(0.2)))
        .padding(.horizontal, 10)

        VStack(spacing: 6) {
            Button {
                Task { await stager.retry() }
            } label: {
                Text(Self.failedActions[0]).frame(maxWidth: .infinity)
            }
            .buttonStyle(.glassNeutral(colorScheme: colorScheme))

            Button {
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                pasteboard.setString(reason, forType: .string)
                withAnimation(.easeOut(duration: 0.15)) { justCopied = true }
                Task {
                    try? await Task.sleep(nanoseconds: 1_600_000_000)
                    withAnimation(.easeOut(duration: 0.2)) { justCopied = false }
                }
            } label: {
                HStack(spacing: 5) {
                    if justCopied {
                        Image(systemName: "checkmark")
                            .transition(.scale.combined(with: .opacity))
                    }
                    Text(Self.copyLabel(justCopied: justCopied))
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glassFooter(colorScheme: colorScheme, foregroundOpacity: 0.65))

        }
        .padding(10)
    }
}
