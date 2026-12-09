import Foundation
import Testing
@testable import NtfsmacGUI
@testable import HelperShared

@MainActor
final class FakeCLIStaging: CLIStaging {
    struct Call: Equatable { var installScriptPath: String }
    private(set) var calls: [Call] = []
    var stubbedResult = CommandResult(output: "ok", exitCode: 0)
    var stubbedError: Error?
    /// Answers to the password-free reachability check, in order; then `true`.
    var reachability: [Bool] = []
    private(set) var reachabilityChecks = 0

    func helperIsReachable() async -> Bool {
        reachabilityChecks += 1
        return reachability.isEmpty ? true : reachability.removeFirst()
    }

    func stageCLI(installScriptPath: String) async throws -> CommandResult {
        calls.append(Call(installScriptPath: installScriptPath))
        if let stubbedError { throw stubbedError }
        return stubbedResult
    }
}

@MainActor @Test func stageIfNeededStillCallsStageCLIWhenAlreadyInstalledSoHelperCanDetectStaleness() async throws {
    // A new app build re-blesses the helper but, before this fix, never re-staged the CLI
    // (CLIAutoStager skipped on "any ntfsmac installed"). The installed `ntfsmac` then stayed
    // stale and rejected flags the new helper sent (e.g. --ignore-permissions). stageCLI is now
    // idempotent — the helper no-ops when the installed tree hash matches its pinned hash — so
    // it's safe (and required) to call even when the CLI is already present.
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let binPath = dir.appendingPathComponent("ntfsmac").path
    FileManager.default.createFile(atPath: binPath, contents: Data())
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binPath)

    let checker = CLIInstallChecker(candidatePaths: [binPath], anylinuxfsPaths: [binPath])
    let helper = FakeCLIStaging()
    let stager = CLIAutoStager(
        helper: helper, checker: checker,
        bundleResourcesURL: URL(fileURLWithPath: "/Applications/ntfsmac.app/Contents/Resources"),
        installedRuntimeHash: { "hash-of-an-older-build" }, expectedRuntimeHash: "hash-of-this-build"
    )

    await stager.stageIfNeeded()

    #expect(helper.calls.count == 1, "CLI present but possibly stale — must still call stageCLI so the helper can no-op-or-reinstall")
}

// Staging asks for an admin password (per-operation authorization), so a runtime that is present
// and carries this build's marker must not trigger it again on every launch.
@MainActor @Test func stageIfNeededSkipsTheHelperWhenTheRuntimeIsCurrent() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let binPath = dir.appendingPathComponent("ntfsmac").path
    FileManager.default.createFile(atPath: binPath, contents: Data())
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binPath)

    let checker = CLIInstallChecker(candidatePaths: [binPath], anylinuxfsPaths: [binPath])
    let helper = FakeCLIStaging()
    let stager = CLIAutoStager(
        helper: helper, checker: checker,
        bundleResourcesURL: URL(fileURLWithPath: "/Applications/ntfsmac.app/Contents/Resources"),
        installedRuntimeHash: { "hash-of-this-build\n" }, expectedRuntimeHash: "hash-of-this-build"
    )

    await stager.stageIfNeeded()

    #expect(helper.calls.isEmpty)
    #expect(stager.phase == .succeeded)
    #expect(checker.isInstalled)
}

@MainActor @Test func stageIfNeededStagesWhenTheMarkerMatchesButTheRuntimeIsGone() async {
    let checker = CLIInstallChecker(candidatePaths: ["/nonexistent/bin/ntfsmac"], anylinuxfsPaths: ["/nonexistent/bin/anylinuxfs"])
    let helper = FakeCLIStaging()
    let stager = CLIAutoStager(
        helper: helper, checker: checker,
        bundleResourcesURL: URL(fileURLWithPath: "/Applications/ntfsmac.app/Contents/Resources"),
        installedRuntimeHash: { "hash-of-this-build" }, expectedRuntimeHash: "hash-of-this-build"
    )

    await stager.stageIfNeeded()

    #expect(helper.calls.count == 1)
}

@MainActor @Test func stageIfNeededCallsHelperWithBundledInstallScriptPath() async {
    let checker = CLIInstallChecker(candidatePaths: ["/nonexistent/bin/ntfsmac"])
    let helper = FakeCLIStaging()
    let stager = CLIAutoStager(helper: helper, checker: checker, bundleResourcesURL: URL(fileURLWithPath: "/Applications/ntfsmac.app/Contents/Resources"))

    await stager.stageIfNeeded()

    #expect(helper.calls.count == 1)
    #expect(helper.calls[0].installScriptPath == "/Applications/ntfsmac.app/Contents/Resources/cli-src/install.sh")
}

@MainActor @Test func stageIfNeededOnlyAttemptsOncePerLaunch() async {
    let checker = CLIInstallChecker(candidatePaths: ["/nonexistent/bin/ntfsmac"])
    let helper = FakeCLIStaging()
    let stager = CLIAutoStager(helper: helper, checker: checker, bundleResourcesURL: URL(fileURLWithPath: "/Applications/ntfsmac.app/Contents/Resources"))

    await stager.stageIfNeeded()
    await stager.stageIfNeeded()

    #expect(helper.calls.count == 1, "staging failed and CLI still isn't present — must not retry silently in a loop")
}

@MainActor @Test func stageIfNeededDoesNothingWithoutAResolvableBundleURL() async {
    let checker = CLIInstallChecker(candidatePaths: ["/nonexistent/bin/ntfsmac"])
    let helper = FakeCLIStaging()
    let stager = CLIAutoStager(helper: helper, checker: checker, bundleResourcesURL: nil)

    await stager.stageIfNeeded()

    #expect(helper.calls.isEmpty)
}

@MainActor @Test func stageIfNeededSurfacesTheFailureReasonWhenStagingThrows() async {
    let checker = CLIInstallChecker(candidatePaths: ["/nonexistent/bin/ntfsmac"])
    let helper = FakeCLIStaging()
    helper.stubbedError = HelperClientError.helper("rejected: cli-src content does not match the hash pinned into this helper at build time — refusing (possible tampering)")
    let stager = CLIAutoStager(helper: helper, checker: checker, bundleResourcesURL: URL(fileURLWithPath: "/Applications/ntfsmac.app/Contents/Resources"), connectionRetryDelayNanoseconds: 1_000_000)

    await stager.stageIfNeeded()

    #expect(stager.lastFailureReason == "rejected: cli-src content does not match the hash pinned into this helper at build time — refusing (possible tampering)")
}

@MainActor @Test func stageIfNeededSurfacesTheFailureReasonWhenInstallScriptExitsNonzero() async {
    // Silent-failure-hunter finding (2026-07-13, CRITICAL): `stageCLI` only *throws* on its own
    // input-validation guards — a real `install.sh` failure (bad arch, codesign failure) still
    // replies with XPC success, carrying a nonzero exitCode and the real diagnostic text in
    // `result.output`. That text must not be silently discarded.
    let checker = CLIInstallChecker(candidatePaths: ["/nonexistent/bin/ntfsmac"])
    let helper = FakeCLIStaging()
    helper.stubbedResult = CommandResult(output: "install.sh: HARD-STOP — ntfsmac requires Apple Silicon (arm64), detected 'x86_64'", exitCode: 1)
    let stager = CLIAutoStager(helper: helper, checker: checker, bundleResourcesURL: URL(fileURLWithPath: "/Applications/ntfsmac.app/Contents/Resources"))

    await stager.stageIfNeeded()

    #expect(stager.lastFailureReason == "install.sh: HARD-STOP — ntfsmac requires Apple Silicon (arm64), detected 'x86_64'")
}

@MainActor @Test func retryBypassesTheOneShotGuardAndClearsTheFailureReasonOnSuccess() async {
    // The automatic attempt (`stageIfNeeded`) fails and sets `didAttempt` — a second automatic
    // call must stay a no-op (`stageIfNeededOnlyAttemptsOncePerLaunch` covers that). `retry()` is
    // the explicit exception: an in-app button tap must still be able to try again and clear a
    // stale failure reason once it succeeds. Doesn't assert an exact call count for the first
    // attempt — `attemptStage()` internally blanket-retries a connection-level error up to
    // `connectionRetryAttempts` times on its own (see `CLIAutoStager.swift`), so a permanently-set
    // `stubbedError` legitimately drives multiple calls before `stageIfNeeded()` even returns.
    let checker = CLIInstallChecker(candidatePaths: ["/nonexistent/bin/ntfsmac"])
    let helper = FakeCLIStaging()
    helper.stubbedError = HelperClientError.proxyUnavailable
    let stager = CLIAutoStager(helper: helper, checker: checker, bundleResourcesURL: URL(fileURLWithPath: "/Applications/ntfsmac.app/Contents/Resources"), connectionRetryDelayNanoseconds: 1_000_000)

    await stager.stageIfNeeded()
    let callsAfterFirstAttempt = helper.calls.count
    #expect(callsAfterFirstAttempt > 0)
    #expect(stager.lastFailureReason != nil)

    helper.stubbedError = nil
    await stager.retry()

    #expect(helper.calls.count == callsAfterFirstAttempt + 1, "retry() must actually re-invoke staging, not just re-check the filesystem")
    #expect(stager.lastFailureReason == nil)
}

@MainActor
private final class DelayingCLIStaging: CLIStaging {
    func helperIsReachable() async -> Bool { true }
    var onStage: (@MainActor () -> Void)?
    func stageCLI(installScriptPath: String) async throws -> CommandResult {
        onStage?()
        return CommandResult(output: "ok", exitCode: 0)
    }
}

@MainActor @Test func isStagingIsTrueDuringStageExecution() async {
    let checker = CLIInstallChecker(candidatePaths: ["/nonexistent/bin/ntfsmac"])
    let helper = DelayingCLIStaging()
    let stager = CLIAutoStager(
        helper: helper,
        checker: checker,
        bundleResourcesURL: URL(fileURLWithPath: "/Applications/ntfsmac.app/Contents/Resources")
    )

    var observedStaging = false
    helper.onStage = {
        observedStaging = stager.isStaging
    }

    await stager.stageIfNeeded()
    #expect(observedStaging == true)
    #expect(stager.isStaging == false)
}

// MARK: - CLIStagingPhase (issue #29)
// "Never attempted", "helper unreachable" and "succeeded but the checker never saw the CLI" all
// used to render as the same endless "Setting up…" spinner because the view inferred progress
// from `lastFailureReason == nil`. The stager now publishes an explicit phase.

@MainActor @Test func phaseStartsIdleAndMovesThroughStagingToSucceeded() async {
    let checker = CLIInstallChecker(candidatePaths: ["/nonexistent/bin/ntfsmac"])
    let helper = DelayingCLIStaging()
    let stager = CLIAutoStager(helper: helper, checker: checker, bundleResourcesURL: URL(fileURLWithPath: "/Applications/ntfsmac.app/Contents/Resources"))
    #expect(stager.phase == .idle)

    var observedPhase: CLIStagingPhase?
    helper.onStage = { observedPhase = stager.phase }

    await stager.stageIfNeeded()
    #expect(observedPhase == .staging)
    #expect(stager.phase == .succeeded)
    #expect(stager.lastFailureReason == nil)
}

@MainActor @Test func phaseFailsWithTheExactInstallScriptOutputOnNonzeroExit() async {
    let checker = CLIInstallChecker(candidatePaths: ["/nonexistent/bin/ntfsmac"])
    let helper = FakeCLIStaging()
    let output = "helper: refused execution of /tmp/ntfsmac-stage-X/cli-src/install.sh: /private/tmp is not root-owned or is group/world-writable"
    helper.stubbedResult = CommandResult(output: output, exitCode: -1)
    let stager = CLIAutoStager(helper: helper, checker: checker, bundleResourcesURL: URL(fileURLWithPath: "/Applications/ntfsmac.app/Contents/Resources"))

    await stager.stageIfNeeded()

    #expect(stager.phase == .failed(reason: output))
    #expect(stager.lastFailureReason == output)
    #expect(stager.isStaging == false)
}

@MainActor @Test func phaseFailsRatherThanStayingIdleWhenTheHelperNeverAnswers() async {
    let checker = CLIInstallChecker(candidatePaths: ["/nonexistent/bin/ntfsmac"])
    let helper = FakeCLIStaging()
    helper.stubbedError = HelperClientError.proxyUnavailable
    let stager = CLIAutoStager(helper: helper, checker: checker, bundleResourcesURL: URL(fileURLWithPath: "/Applications/ntfsmac.app/Contents/Resources"), connectionRetryDelayNanoseconds: 1_000_000)

    await stager.stageIfNeeded()

    guard case .failed(let reason) = stager.phase else {
        Issue.record("expected .failed after exhausting connection retries, got \(stager.phase)")
        return
    }
    #expect(reason == MountController.describe(HelperClientError.proxyUnavailable))
}

@MainActor @Test func retryFromFailedEndsSucceeded() async {
    let checker = CLIInstallChecker(candidatePaths: ["/nonexistent/bin/ntfsmac"])
    let helper = FakeCLIStaging()
    helper.stubbedResult = CommandResult(output: "boom", exitCode: 1)
    let stager = CLIAutoStager(helper: helper, checker: checker, bundleResourcesURL: URL(fileURLWithPath: "/Applications/ntfsmac.app/Contents/Resources"))

    await stager.stageIfNeeded()
    #expect(stager.phase == .failed(reason: "boom"))

    helper.stubbedResult = CommandResult(output: "ok", exitCode: 0)
    await stager.retry()
    #expect(stager.phase == .succeeded)
}

@MainActor @Test func retryWithoutBundledResourcesFailsVisibly() async {
    let checker = CLIInstallChecker(candidatePaths: ["/nonexistent/bin/ntfsmac"])
    let stager = CLIAutoStager(helper: FakeCLIStaging(), checker: checker, bundleResourcesURL: nil)

    await stager.retry()

    guard case .failed = stager.phase else {
        Issue.record("missing bundle resources must surface as a failure, got \(stager.phase)")
        return
    }
}

@MainActor @Test func resetReturnsToIdle() async {
    let checker = CLIInstallChecker(candidatePaths: ["/nonexistent/bin/ntfsmac"])
    let helper = FakeCLIStaging()
    helper.stubbedResult = CommandResult(output: "boom", exitCode: 1)
    let stager = CLIAutoStager(helper: helper, checker: checker, bundleResourcesURL: URL(fileURLWithPath: "/Applications/ntfsmac.app/Contents/Resources"))
    await stager.stageIfNeeded()

    stager.reset()

    #expect(stager.phase == .idle)
    #expect(stager.lastFailureReason == nil)
}

// MARK: - CLIMissingView presentation

@Test func cliMissingPresentationShowsSpinnerOnlyWhileStagingOrDuringTheIdleGrace() {
    #expect(CLIMissingView.presentation(for: .staging, idleGraceElapsed: false) == .settingUp)
    #expect(CLIMissingView.presentation(for: .staging, idleGraceElapsed: true) == .settingUp)
    #expect(CLIMissingView.presentation(for: .idle, idleGraceElapsed: false) == .settingUp)
}

@Test func cliMissingPresentationNeverSpinsOnFailure() {
    #expect(CLIMissingView.presentation(for: .failed(reason: "real reason"), idleGraceElapsed: false) == .failed(reason: "real reason"))
    #expect(CLIMissingView.presentation(for: .failed(reason: "real reason"), idleGraceElapsed: true) == .failed(reason: "real reason"))
}

@Test func cliMissingPresentationTurnsAStalledIdleIntoARetryableFailure() {
    guard case .failed(let reason) = CLIMissingView.presentation(for: .idle, idleGraceElapsed: true) else {
        Issue.record("idle past the grace period must not keep spinning")
        return
    }
    #expect(reason.contains("Retry"))
}

@Test func cliMissingPresentationExplainsASuccessThatLeftNoCLI() {
    // The view is only on screen while the CLI is missing, so "succeeded" here means install.sh
    // reported success but nothing landed where the checker looks — a failure, not progress.
    guard case .failed(let reason) = CLIMissingView.presentation(for: .succeeded, idleGraceElapsed: false) else {
        Issue.record("succeeded-but-missing must not render as a spinner")
        return
    }
    #expect(reason.contains(installPrefix))
}

@Test func stagingPhaseDiagnosticDetail() {
    #expect(CLIStagingPhase.idle.diagnosticDetail == nil)
    #expect(CLIStagingPhase.failed(reason: "why").diagnosticDetail == "why")
    #expect(CLIStagingPhase.staging.diagnosticDetail != nil)
    #expect(CLIStagingPhase.succeeded.diagnosticDetail != nil)
}


// Regression: every connection-level retry of `stageCLI` asked for a new approval, so a helper
// that rejected the app (an older helper macOS refused to replace) meant endless password sheets.
// Waiting for the helper costs no password; setup itself is one approval, one call.
@MainActor @Test func aFailedSetupCallIsNeverRetriedWithAnotherPasswordPrompt() async {
    let checker = CLIInstallChecker(candidatePaths: ["/nonexistent/bin/ntfsmac"])
    let helper = FakeCLIStaging()
    helper.stubbedError = HelperClientError.helper("The connection to service named com.khr898.ntfsmac.helper was invalidated.")
    let stager = CLIAutoStager(helper: helper, checker: checker, bundleResourcesURL: URL(fileURLWithPath: "/Applications/ntfsmac.app/Contents/Resources"), connectionRetryDelayNanoseconds: 1_000_000)

    await stager.stageIfNeeded()

    #expect(helper.calls.count == 1, "one setup attempt = one approval")
    #expect(stager.lastFailureReason != nil)
}

@MainActor @Test func aHelperThatWontAnswerFailsWithoutAskingForAPassword() async {
    let checker = CLIInstallChecker(candidatePaths: ["/nonexistent/bin/ntfsmac"])
    let helper = FakeCLIStaging()
    helper.reachability = Array(repeating: false, count: 50)
    let stager = CLIAutoStager(helper: helper, checker: checker, bundleResourcesURL: URL(fileURLWithPath: "/Applications/ntfsmac.app/Contents/Resources"), connectionRetryDelayNanoseconds: 1_000_000)

    await stager.stageIfNeeded()

    #expect(helper.calls.isEmpty, "no approval is requested for a helper that can't be reached")
    #expect(helper.reachabilityChecks <= 10, "the wait is bounded")
    #expect(stager.lastFailureReason?.contains("Settings") == true, "says how to fix it: reinstall the helper")
}

@MainActor @Test func aHelperStillStartingIsWaitedForBeforeTheOneSetupCall() async {
    let checker = CLIInstallChecker(candidatePaths: ["/nonexistent/bin/ntfsmac"])
    let helper = FakeCLIStaging()
    helper.reachability = [false, false, true]
    let stager = CLIAutoStager(helper: helper, checker: checker, bundleResourcesURL: URL(fileURLWithPath: "/Applications/ntfsmac.app/Contents/Resources"), connectionRetryDelayNanoseconds: 1_000_000)

    await stager.stageIfNeeded()

    #expect(helper.reachabilityChecks == 3)
    #expect(helper.calls.count == 1)
    #expect(stager.phase == .succeeded)
}
