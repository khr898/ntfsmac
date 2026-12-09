import Foundation
import HelperShared

/// Narrow seam over `HelperClient.stageCLI` — same DI pattern `MountController`'s
/// `HelperMounting` already uses, so tests never need a real `NSXPCConnection`.
@MainActor
public protocol CLIStaging {
    /// Password-free check that the helper answers (its `version` call needs no approval).
    func helperIsReachable() async -> Bool
    func stageCLI(installScriptPath: String) async throws -> CommandResult
}

extension HelperClient: CLIStaging {
    public func helperIsReachable() async -> Bool {
        (try? await version()) != nil
    }
}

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

    /// Right after a fresh `SMJobBless` the daemon may not be listening yet. That race is waited
    /// out with the password-free `helperIsReachable()` check (6 tries, ~4 s by default), never by
    /// retrying `stageCLI` itself: every `stageCLI` call needs its own administrator approval, so
    /// retrying it asked for the password again and again when the helper refused the app.
    private static let connectionRetryAttempts = 6

    static let unreachableHelperReason = "ntfsmac can't reach its helper. Open Settings and choose Reinstall to set it up again."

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
        var reachable = false
        for attempt in 1...Self.connectionRetryAttempts {
            if await helper.helperIsReachable() {
                reachable = true
                break
            }
            if attempt < Self.connectionRetryAttempts {
                try? await Task.sleep(nanoseconds: connectionRetryDelayNanoseconds)
            }
        }
        guard reachable else { return .failed(reason: Self.unreachableHelperReason) }

        // One attempt, one approval. A failure is shown; only the user's Retry asks again.
        do {
            let result = try await helper.stageCLI(installScriptPath: installScriptPath)
            // `stageCLI` only throws on its own guards or a broken connection; a real
            // `install.sh` failure replies with a nonzero exitCode and its text in `output`.
            guard result.exitCode == 0 else {
                return .failed(reason: result.output)
            }
            return .succeeded
        } catch {
            return .failed(reason: MountController.describe(error))
        }
    }
}
