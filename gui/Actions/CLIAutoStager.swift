import Foundation
import HelperShared

/// Narrow seam over `HelperClient.stageCLI` — same DI pattern `MountController`'s
/// `HelperMounting` already uses, so tests never need a real `NSXPCConnection`.
@MainActor
public protocol CLIStaging {
    func stageCLI(installScriptPath: String) async throws -> CommandResult
}

extension HelperClient: CLIStaging {}

/// Explicit staging state (issue #29). The view used to infer "still setting up" from
/// `lastFailureReason == nil`, so never-attempted, helper-unreachable and succeeded-but-missing
/// all rendered as the same endless spinner.
public enum CLIStagingPhase: Equatable, Sendable {
    /// Not attempted yet this launch (or reset after a helper reinstall).
    case idle
    /// A `stageCLI` helper call is in flight.
    case staging
    case succeeded
    case failed(reason: String)

    /// What Diagnose should say about staging when the CLI is missing; `nil` = never attempted.
    public var diagnosticDetail: String? {
        switch self {
        case .idle: nil
        case .staging: "setup is still running"
        case .succeeded: "setup reported success, but ntfsmac wasn't found in \(installPrefix)"
        case .failed(let reason): reason
        }
    }
}

/// Runs once a fresh helper install completes: stages the CLI/vendored binaries in the
/// background via the bundled `install.sh` (`HelperService.stageCLI`, already root) so a
/// GUI-only install needs zero separate Terminal step — the explicit product requirement this
/// exists for. A no-op if the CLI is already present (any install path) or already attempted
/// this launch; never retried silently in a loop if staging fails automatically — `retry()` is
/// the deliberate exception, an explicit user tap on `CLIMissingView`'s button, never called on a
/// timer or from `stageIfNeeded()` itself. `phase` is `ObservableObject`-published so that view
/// can show *why* setup didn't complete instead of a generic dead end.
@MainActor
public final class CLIAutoStager: ObservableObject {
    @Published public private(set) var phase: CLIStagingPhase = .idle

    public var isStaging: Bool { phase == .staging }

    public var lastFailureReason: String? {
        if case .failed(let reason) = phase { return reason }
        return nil
    }

    private let helper: any CLIStaging
    private let checker: CLIInstallChecker
    private let bundleResourcesURL: URL?
    private let connectionRetryDelayNanoseconds: UInt64
    private let installedRuntimeHash: () -> String?
    private let expectedRuntimeHash: String
    private var didAttempt = false

    /// `connectionRetryDelayNanoseconds` injectable, like `HelperInstaller.staleCheckTimeoutNanoseconds`
    /// — lets tests use a near-zero delay instead of the real ~4s production wait.
    public init(
        helper: any CLIStaging = HelperClient(),
        checker: CLIInstallChecker,
        bundleResourcesURL: URL? = Bundle.main.resourceURL,
        connectionRetryDelayNanoseconds: UInt64 = 800_000_000,
        installedRuntimeHash: @escaping () -> String? = CLIAutoStager.readInstalledRuntimeHash,
        expectedRuntimeHash: String = GeneratedCLIManifest.expectedTreeHashHex
    ) {
        self.helper = helper
        self.checker = checker
        self.bundleResourcesURL = bundleResourcesURL
        self.connectionRetryDelayNanoseconds = connectionRetryDelayNanoseconds
        self.installedRuntimeHash = installedRuntimeHash
        self.expectedRuntimeHash = expectedRuntimeHash
    }

    /// The marker the helper writes (world-readable) after it staged the runtime: the tree hash of
    /// the app build that staged it.
    public nonisolated static func readInstalledRuntimeHash() -> String? {
        try? String(contentsOfFile: "\(installPrefix)/libexec/ntfsmac/cli-tree.sha256", encoding: .utf8)
    }

    /// Present, and staged by this exact app build. Staging then has nothing to do, so skipping it
    /// avoids an admin password prompt on every launch.
    private var runtimeIsCurrent: Bool {
        checker.check()
        guard checker.isInstalled else { return false }
        return installedRuntimeHash()?.trimmingCharacters(in: .whitespacesAndNewlines) == expectedRuntimeHash
    }

    public func stageIfNeeded() async {
        guard !didAttempt else { return }
        guard bundleResourcesURL != nil else { return }
        // "Installed" alone isn't enough: it may be an older build's runtime, which rejects flags
        // the new helper sends. Skip only when it carries this build's marker; otherwise stage
        // (the helper re-checks the marker itself and re-runs install.sh only when needed).
        didAttempt = true
        if runtimeIsCurrent {
            phase = .succeeded
            return
        }
        await attemptStage()
    }

    /// User-initiated retry from `CLIMissingView` — bypasses the one-shot `didAttempt` guard
    /// deliberately. Safe to call repeatedly on button taps; each call is its own attempt, not a
    /// loop this class drives on its own.
    public func retry() async {
        await attemptStage()
    }

    public func reset() {
        didAttempt = false
        phase = .idle
    }

    /// Bounded retry for the *connection*, not the install: right after a fresh `SMJobBless`,
    /// launchd has registered the job but the daemon process may not be listening yet, so the
    /// very first XPC call here can lose that race and throw a connection-level error (Apple's
    /// own "Couldn't communicate with a helper application.") that has nothing to do with
    /// `install.sh` itself. Safe to blanket-retry any thrown error: `stageCLI` only ever throws
    /// on its own input-validation guards or a broken connection — a real `install.sh` failure
    /// always replies with XPC success (nonzero `exitCode`, handled below, never retried).
    /// 6 attempts, `connectionRetryDelayNanoseconds` apart (~4s total by default) — matches
    /// `HelperInstaller`'s existing bounded-wait budget for the same cold-daemon-spin-up race.
    private static let connectionRetryAttempts = 6

    private func attemptStage() async {
        phase = .staging
        phase = await stageOnce()
        checker.check()
    }

    private func stageOnce() async -> CLIStagingPhase {
        checker.check()
        guard let resourcesURL = bundleResourcesURL else {
            return .failed(reason: "ntfsmac.app is missing its bundled setup resources — reinstall the app.")
        }

        let installScriptPath = resourcesURL.appendingPathComponent("cli-src/install.sh").path
        for attempt in 1...Self.connectionRetryAttempts {
            do {
                let result = try await helper.stageCLI(installScriptPath: installScriptPath)
                // Silent-failure-hunter finding (2026-07-13, CRITICAL): `stageCLI` only *throws* on
                // its own input-validation guards — a real `install.sh` failure (bad arch, codesign
                // failure) still replies with XPC success, carrying a nonzero exitCode and the real
                // diagnostic text in `result.output`. Discarding the result here silently dropped
                // that text, contradicting this class's own doc comment about `lastFailureReason`.
                guard result.exitCode == 0 else {
                    return .failed(reason: result.output)
                }
                return .succeeded
            } catch OperationAuthorizationError.cancelled {
                // Never re-prompt on its own after the user dismissed the sheet; Retry asks again.
                return .failed(reason: MountController.describe(OperationAuthorizationError.cancelled))
            } catch {
                guard attempt < Self.connectionRetryAttempts else {
                    return .failed(reason: MountController.describe(error))
                }
                try? await Task.sleep(nanoseconds: connectionRetryDelayNanoseconds)
            }
        }
        return .failed(reason: "Setup did not complete.")
    }
}
