import Foundation
import Testing
import HelperShared
@testable import NtfsmacGUI

// GUI-PLAN.md v1 feature 8. Acceptance: mock the install service; assert install/skip/deny
// branches.

private let testExpectedVersion = "test-build-hash"

private struct FakeInstallService: HelperInstallService {
    let alreadyInstalled: Bool
    let outcome: HelperInstallOutcome

    func isInstalled(label: String) -> Bool { alreadyInstalled }
    func bless(label: String) -> HelperInstallOutcome { outcome }
}

/// Counts `stripQuarantine()` calls the same way `CountingInstallService` counts `bless()` —
/// proving `install()` actually invokes it (and does so before `bless()`, matching the real
/// fresh-machine failure mode: a still-quarantined embedded helper tool must be cleaned before
/// `SMJobBless` copies it out to `/Library/PrivilegedHelperTools/`).
private final class FakeQuarantineStripper: QuarantineStripping, @unchecked Sendable {
    private let lock = NSLock()
    private var _callCount = 0

    var callCount: Int {
        lock.lock(); defer { lock.unlock() }
        return _callCount
    }

    func stripQuarantine() {
        lock.lock(); _callCount += 1; lock.unlock()
    }
}

/// Reports whatever version `installIfNeededSkipsWhenAlreadyInstalled`-style tests need a
/// registered helper to look "current" (`versionResult` matching `testExpectedVersion`), or lets
/// staleness tests simulate a mismatched/unresponsive one. Counts `uninstallHelper()` calls the
/// same way `CountingInstallService` counts `bless()` — proving the self-heal path actually ran,
/// not just that the end state happens to converge.
@MainActor
private final class FakeStaleDetector: StaleHelperDetecting, Sendable {
    var versionResult: Result<String, Error> = .success(testExpectedVersion)
    private(set) var uninstallCallCount = 0
    // Simulates a helper old/wedged enough to never resolve `version()` at all — the exact case
    // `withStaleCheckTimeout` exists for. `Task.sleep` here vastly outlasts any test's injected
    // timeout, so it proves the bound actually fires rather than the call happening to finish fast.
    var hangsOnVersion = false

    init(versionResult: Result<String, Error> = .success(testExpectedVersion)) {
        self.versionResult = versionResult
    }

    func version() async throws -> String {
        if hangsOnVersion {
            try await Task.sleep(nanoseconds: 60_000_000_000)
        }
        return try versionResult.get()
    }

    /// When set, removing the stale helper doesn't work (it refuses the new app), so the next
    /// install leaves it in place, as macOS does with a helper whose build number is higher.
    var staleHelperSurvivesReinstall = false

    func uninstallStaleHelper() async throws -> CommandResult {
        uninstallCallCount += 1
        if !staleHelperSurvivesReinstall {
            versionResult = .success(testExpectedVersion)
            hangsOnVersion = false
        }
        return CommandResult(output: "uninstalled", exitCode: 0)
    }
}

/// Counts `bless()` calls so a test can prove `installIfNeeded()` does — or does not — re-prompt.
/// `MenuBarExtra(.window)` rebuilds `FirstRunView` (and refires its `.task`) every time the
/// popover reopens, so this simulates "user taps the menu icon again" after a denial/failure.
private final class CountingInstallService: HelperInstallService, @unchecked Sendable {
    private let lock = NSLock()
    private var _blessCallCount = 0
    let alreadyInstalled: Bool
    let outcome: HelperInstallOutcome

    init(alreadyInstalled: Bool, outcome: HelperInstallOutcome) {
        self.alreadyInstalled = alreadyInstalled
        self.outcome = outcome
    }

    var blessCallCount: Int {
        lock.lock(); defer { lock.unlock() }
        return _blessCallCount
    }

    func isInstalled(label: String) -> Bool { alreadyInstalled }

    func bless(label: String) -> HelperInstallOutcome {
        lock.lock(); _blessCallCount += 1; lock.unlock()
        return outcome
    }
}

/// `bless()` is real production code's synchronous, blocking API (matches `SMJobBless` itself).
/// This double blocks on a semaphore until the test calls `resume(with:)` — it runs on the
/// `DispatchQueue.global` thread `HelperInstaller.runOffCooperativePool` dispatches to, so
/// blocking here is exactly what the real synchronous call does, not a test artifact.
private final class BlockingInstallService: HelperInstallService, @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var _blessCallCount = 0
    private var outcome: HelperInstallOutcome = .installed

    var blessCallCount: Int {
        lock.lock(); defer { lock.unlock() }
        return _blessCallCount
    }

    func isInstalled(label: String) -> Bool { false }

    func bless(label: String) -> HelperInstallOutcome {
        lock.lock()
        _blessCallCount += 1
        lock.unlock()
        semaphore.wait()
        lock.lock()
        defer { lock.unlock() }
        return outcome
    }

    func resume(with outcome: HelperInstallOutcome) {
        lock.lock()
        self.outcome = outcome
        lock.unlock()
        semaphore.signal()
    }
}

@MainActor
@Test func installIfNeededSkipsWhenAlreadyInstalledAndCurrent() async {
    // `outcome` is deliberately `.failed` (not `.installed`): if `installIfNeeded()` ever called
    // `bless()` instead of actually skipping, the final state would be `.failed`, not
    // `.installed` — proves the skip path is taken, not just that both paths happen to converge.
    let service = FakeInstallService(alreadyInstalled: true, outcome: .failed("bless() should not have been called"))
    let staleDetector = FakeStaleDetector(versionResult: .success(testExpectedVersion))
    let installer = HelperInstaller(service: service, staleDetector: staleDetector, label: "com.khr898.ntfsmac.helper", expectedVersion: testExpectedVersion)

    await installer.installIfNeeded()

    #expect(installer.state == .installed)
    #expect(staleDetector.uninstallCallCount == 0)
}

@MainActor
@Test func installIfNeededSelfHealsWhenRegisteredHelperReportsAMismatchedVersion() async {
    // Simulates a daemon left running from a previous build: `SMJobCopyDictionary` sees it as
    // "installed", but its baked-in hash is stale. Real fix: clear it out via its own still-live
    // `uninstallHelper`, then bless a fresh one — same one-auth-prompt path a first install takes.
    let service = CountingInstallService(alreadyInstalled: true, outcome: .installed)
    let staleDetector = FakeStaleDetector(versionResult: .success("old-build-hash"))
    let installer = HelperInstaller(service: service, staleDetector: staleDetector, label: "com.khr898.ntfsmac.helper", expectedVersion: testExpectedVersion)

    await installer.installIfNeeded()

    #expect(staleDetector.uninstallCallCount == 1)
    #expect(service.blessCallCount == 1)
    #expect(installer.state == .installed)
}

@MainActor
@Test func installIfNeededSelfHealsWhenRegisteredHelperDoesNotRespond() async {
    // A helper old enough to predate `version()` entirely (or just wedged) can't answer at all —
    // reads as stale exactly like a mismatched hash, not as "installed" by default.
    let service = CountingInstallService(alreadyInstalled: true, outcome: .installed)
    let staleDetector = FakeStaleDetector(versionResult: .failure(HelperClientError.proxyUnavailable))
    let installer = HelperInstaller(service: service, staleDetector: staleDetector, label: "com.khr898.ntfsmac.helper", expectedVersion: testExpectedVersion)

    await installer.installIfNeeded()

    #expect(staleDetector.uninstallCallCount == 1)
    #expect(service.blessCallCount == 1)
    #expect(installer.state == .installed)
}

@MainActor
@Test func installIfNeededSelfHealsWhenRegisteredHelperHangsInsteadOfAnswering() async {
    // A helper old enough to predate `version()` entirely can leave the reply continuation
    // unresolved rather than erroring cleanly (same hang class `HelperClient.call()`'s own doc
    // comment already covers for known selectors — this is the unknown-future-selector version of
    // it). `withStaleCheckTimeout`'s bound is what turns that into "treat as stale" instead of an
    // indefinite wait; a real 5s default would make this test slow, so a 50ms timeout is injected.
    let service = CountingInstallService(alreadyInstalled: true, outcome: .installed)
    let staleDetector = FakeStaleDetector()
    staleDetector.hangsOnVersion = true
    let installer = HelperInstaller(
        service: service,
        staleDetector: staleDetector,
        label: "com.khr898.ntfsmac.helper",
        expectedVersion: testExpectedVersion,
        staleCheckTimeoutNanoseconds: 50_000_000
    )

    await installer.installIfNeeded()

    #expect(staleDetector.uninstallCallCount == 1)
    #expect(service.blessCallCount == 1)
    #expect(installer.state == .installed)
}

@MainActor
@Test func installStripsQuarantineBeforeEveryBlessAttempt() async {
    let service = FakeInstallService(alreadyInstalled: false, outcome: .installed)
    let stripper = FakeQuarantineStripper()
    let installer = HelperInstaller(service: service, staleDetector: FakeStaleDetector(), quarantineStripper: stripper, label: "com.khr898.ntfsmac.helper", expectedVersion: testExpectedVersion)

    await installer.install()
    #expect(stripper.callCount == 1)
    #expect(installer.state == .installed)

    // Retry (Preferences "Reinstall") must also strip again — a quarantine tag can persist across
    // attempts on a fresh machine, not just the first one.
    await installer.install()
    #expect(stripper.callCount == 2)
}

@MainActor
@Test func installIfNeededBlessesWhenNotInstalled() async {
    let service = FakeInstallService(alreadyInstalled: false, outcome: .installed)
    let installer = HelperInstaller(service: service, staleDetector: FakeStaleDetector(), label: "com.khr898.ntfsmac.helper", expectedVersion: testExpectedVersion)

    await installer.installIfNeeded()

    #expect(installer.state == .installed)
}

@MainActor
@Test func installSurfacesDenialAsPlainLanguageState() async {
    let service = FakeInstallService(alreadyInstalled: false, outcome: .denied("Authorization was cancelled."))
    let installer = HelperInstaller(service: service, staleDetector: FakeStaleDetector(), label: "com.khr898.ntfsmac.helper", expectedVersion: testExpectedVersion)

    await installer.install()

    #expect(installer.state == .denied("Authorization was cancelled."))
}

@MainActor
@Test func installSurfacesFailureAsPlainLanguageState() async {
    let service = FakeInstallService(alreadyInstalled: false, outcome: .failed("SMJobBless failed for an unknown reason."))
    let installer = HelperInstaller(service: service, staleDetector: FakeStaleDetector(), label: "com.khr898.ntfsmac.helper", expectedVersion: testExpectedVersion)

    await installer.install()

    #expect(installer.state == .failed("SMJobBless failed for an unknown reason."))
}

@MainActor
@Test func retryReusesTheSameInstallPath() async {
    // Do clause: "reuse this path for the Preferences 'Reinstall privileged helper' button" —
    // there's no separate reinstall method; calling install() again after a denial is that
    // reuse, and it must be able to recover to .installed.
    let service = FakeInstallService(alreadyInstalled: false, outcome: .installed)
    let installer = HelperInstaller(service: service, staleDetector: FakeStaleDetector(), label: "com.khr898.ntfsmac.helper", expectedVersion: testExpectedVersion)

    await installer.install()
    #expect(installer.state == .installed)

    await installer.install()
    #expect(installer.state == .installed)
}

@MainActor
@Test func installIfNeededDoesNotReattemptBlessAfterDenial() async {
    // Bug repro: reopening the menu-bar popover recreates `FirstRunView`, refiring its
    // `.task { installIfNeeded() }`. A prior denial/failure must not cause a second `bless()`
    // call (and thus a second OS auth prompt) — only the explicit "Retry" button may do that.
    let service = CountingInstallService(alreadyInstalled: false, outcome: .denied("Authorization was denied — an administrator password is required."))
    let installer = HelperInstaller(service: service, staleDetector: FakeStaleDetector(), label: "com.khr898.ntfsmac.helper", expectedVersion: testExpectedVersion)

    await installer.installIfNeeded()
    #expect(installer.state == .denied("Authorization was denied — an administrator password is required."))
    #expect(service.blessCallCount == 1)

    await installer.installIfNeeded()
    #expect(service.blessCallCount == 1)
}

@MainActor
@Test func installIfNeededDoesNotReattemptBlessAfterFailure() async {
    let service = CountingInstallService(alreadyInstalled: false, outcome: .failed("SMJobBless failed for an unknown reason."))
    let installer = HelperInstaller(service: service, staleDetector: FakeStaleDetector(), label: "com.khr898.ntfsmac.helper", expectedVersion: testExpectedVersion)

    await installer.installIfNeeded()
    #expect(service.blessCallCount == 1)

    await installer.installIfNeeded()
    #expect(service.blessCallCount == 1)
}

@MainActor
@Test func secondInstallWhileFirstInFlightIsRejected() async {
    let blocking = BlockingInstallService()
    let installer = HelperInstaller(service: blocking, staleDetector: FakeStaleDetector(), label: "com.khr898.ntfsmac.helper", expectedVersion: testExpectedVersion)

    let firstTask = Task { await installer.install() }
    // bless() runs on a real background thread (DispatchQueue.global), not MainActor-serialized
    // — poll until it's actually started rather than assuming a single yield suffices.
    while blocking.blessCallCount == 0 {
        await Task.yield()
    }
    #expect(installer.state == .installing)

    await installer.install()
    #expect(blocking.blessCallCount == 1)

    blocking.resume(with: .installed)
    await firstTask.value

    #expect(blocking.blessCallCount == 1)
    #expect(installer.state == .installed)
}

private final class AtomicBoolBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = false
    var value: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _value }
        set { lock.lock(); defer { lock.unlock() }; _value = newValue }
    }
}

private final class BlessCallTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var authorizationFreed = false
    private var jobBlessReceivedAuth: AuthorizationRef?
    private var jobBlessCalledWhileAlive = false
    private var isInstalledCheckedWhileAlive = false

    func recordFree(_ ref: AuthorizationRef) {
        lock.lock()
        defer { lock.unlock() }
        authorizationFreed = true
    }

    func recordBless(_ auth: AuthorizationRef?) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        jobBlessReceivedAuth = auth
        jobBlessCalledWhileAlive = !authorizationFreed
        return true
    }

    func recordInstalledCheck() -> CFDictionary? {
        lock.lock()
        defer { lock.unlock() }
        isInstalledCheckedWhileAlive = !authorizationFreed
        return [:] as CFDictionary
    }

    var wasFreed: Bool {
        lock.lock(); defer { lock.unlock() }; return authorizationFreed
    }

    var wasBlessCalledWhileAlive: Bool {
        lock.lock(); defer { lock.unlock() }; return jobBlessCalledWhileAlive
    }

    var wasInstalledCheckedWhileAlive: Bool {
        lock.lock(); defer { lock.unlock() }; return isInstalledCheckedWhileAlive
    }

    var receivedAuth: AuthorizationRef? {
        lock.lock(); defer { lock.unlock() }; return jobBlessReceivedAuth
    }
}

@MainActor
@Test func realHelperInstallServiceFailsWhenBlessSucceedsButLaunchdDoesNotRegisterService() {
    let service = RealHelperInstallService(
        authorizationCreate: { (errAuthorizationSuccess, AuthorizationRef(bitPattern: 0xDEADBEEF)!) },
        authorizationFree: { _ in },
        jobBless: { _, _, _, _ in true },
        jobCopyDictionary: { _, _ in nil },
        verificationPollDelayNanoseconds: 0,
        verificationMaxAttempts: 1,
        setupApproval: SetupApprovalCarryOver(free: { _ in }, scheduleExpiry: false)
    )
    let outcome = service.bless(label: "com.khr898.ntfsmac.helper")
    guard case .failed(let message) = outcome else {
        Issue.record("Expected .failed outcome when launchd does not register the service, got \(outcome)")
        return
    }
    #expect(message.contains("launchd refused to register the service"))
    #expect(message.contains("System Settings"))
}

@MainActor
@Test func realHelperInstallServiceSucceedsWhenBlessSucceedsAndLaunchdRegistersService() {
    let service = RealHelperInstallService(
        authorizationCreate: { (errAuthorizationSuccess, AuthorizationRef(bitPattern: 0xDEADBEEF)!) },
        authorizationFree: { _ in },
        jobBless: { _, _, _, _ in true },
        jobCopyDictionary: { _, _ in [:] as CFDictionary },
        verificationPollDelayNanoseconds: 0,
        verificationMaxAttempts: 1,
        setupApproval: SetupApprovalCarryOver(free: { _ in }, scheduleExpiry: false)
    )
    let outcome = service.bless(label: "com.khr898.ntfsmac.helper")
    #expect(outcome == .installed)
}

@MainActor
@Test func realHelperInstallServiceFailsWhenAuthorizationReferenceIsNil() {
    let box = AtomicBoolBox()
    let service = RealHelperInstallService(
        authorizationCreate: { (errAuthorizationSuccess, nil) },
        authorizationFree: { _ in },
        jobBless: { _, _, _, _ in
            box.value = true
            return true
        },
        jobCopyDictionary: { _, _ in [:] as CFDictionary },
        verificationPollDelayNanoseconds: 0,
        verificationMaxAttempts: 1,
        setupApproval: SetupApprovalCarryOver(free: { _ in }, scheduleExpiry: false)
    )
    let outcome = service.bless(label: "com.khr898.ntfsmac.helper")
    guard case .failed = outcome else {
        Issue.record("Expected .failed outcome when authorization reference is nil, got \(outcome)")
        return
    }
    #expect(box.value == false)
}

@MainActor
@Test func realHelperInstallServiceKeepsAuthorizationAliveUntilBlessAndVerificationComplete() {
    let tracker = BlessCallTracker()
    let setupApproval = SetupApprovalCarryOver(free: { _ in }, scheduleExpiry: false)

    let service = RealHelperInstallService(
        authorizationCreate: { (errAuthorizationSuccess, AuthorizationRef(bitPattern: 0xDEADBEEF)!) },
        authorizationFree: { ref in
            tracker.recordFree(ref)
        },
        jobBless: { _, _, auth, _ in
            tracker.recordBless(auth)
        },
        jobCopyDictionary: { _, _ in
            tracker.recordInstalledCheck()
        },
        verificationPollDelayNanoseconds: 0,
        verificationMaxAttempts: 1,
        setupApproval: setupApproval
    )

    let outcome = service.bless(label: "com.khr898.ntfsmac.helper")
    #expect(outcome == .installed)
    #expect(tracker.receivedAuth == AuthorizationRef(bitPattern: 0xDEADBEEF)!)
    #expect(tracker.wasBlessCalledWhileAlive == true)
    #expect(tracker.wasInstalledCheckedWhileAlive == true)
    // Not destroyed here: handed on, once, to the setup step that follows (one password).
    #expect(tracker.wasFreed == false)
    #expect(setupApproval.take(for: [.install]) == AuthorizationRef(bitPattern: 0xDEADBEEF)!)
}



// Regression: macOS keeps an installed helper whose build number is higher than the app's. The
// install then "succeeds" but the old helper stays and refuses this app, so every menu open
// re-installed and asked for the password again. Now the install is checked, and a helper that
// is still the old one is a clear failure that doesn't prompt again on its own.
@MainActor
@Test func anInstallThatLeavesTheOldHelperInPlaceFailsAndDoesNotPromptAgain() async {
    let service = CountingInstallService(alreadyInstalled: true, outcome: .installed)
    let staleDetector = FakeStaleDetector(versionResult: .failure(HelperClientError.proxyUnavailable))
    staleDetector.staleHelperSurvivesReinstall = true
    let installer = HelperInstaller(service: service, staleDetector: staleDetector, label: "com.khr898.ntfsmac.helper", expectedVersion: testExpectedVersion, staleCheckTimeoutNanoseconds: 50_000_000)

    await installer.installIfNeeded()
    #expect(installer.state == .failed(HelperInstaller.olderHelperKeptMessage))
    #expect(service.blessCallCount == 1)

    await installer.installIfNeeded()
    #expect(service.blessCallCount == 1, "reopening the menu must not ask for the password again")
}

@MainActor
@Test func aFreshInstallIsCheckedBeforeItCountsAsInstalled() async {
    let service = CountingInstallService(alreadyInstalled: false, outcome: .installed)
    let staleDetector = FakeStaleDetector(versionResult: .success("old-build-hash"))
    staleDetector.staleHelperSurvivesReinstall = true
    let installer = HelperInstaller(service: service, staleDetector: staleDetector, label: "com.khr898.ntfsmac.helper", expectedVersion: testExpectedVersion, staleCheckTimeoutNanoseconds: 50_000_000)

    await installer.installIfNeeded()

    #expect(installer.state == .failed(HelperInstaller.olderHelperKeptMessage))
}

// Regression: on restart the helper had just exited (Quit stops it) and launchd waited ~10 s
// before starting it again. The 5 s version check timed out, read as "stale", and every restart
// reinstalled the helper with a password prompt. The installed file is now compared with the
// app's own copy first: identical means current, with no XPC round trip to wait on.
@MainActor
@Test func anInstalledHelperIdenticalToTheAppsCopyIsCurrentEvenIfItIsSlowToStart() async {
    let service = CountingInstallService(alreadyInstalled: true, outcome: .installed)
    let staleDetector = FakeStaleDetector()
    staleDetector.hangsOnVersion = true
    let installer = HelperInstaller(service: service, staleDetector: staleDetector, label: "com.khr898.ntfsmac.helper", expectedVersion: testExpectedVersion, staleCheckTimeoutNanoseconds: 50_000_000, installedHelperMatchesApp: { true })

    await installer.installIfNeeded()

    #expect(installer.state == .installed)
    #expect(service.blessCallCount == 0, "no reinstall, no password prompt")
    #expect(staleDetector.uninstallCallCount == 0)
}

@MainActor
@Test func anInstalledHelperThatDiffersFromTheAppsCopyIsReplaced() async {
    let service = CountingInstallService(alreadyInstalled: true, outcome: .installed)
    let staleDetector = FakeStaleDetector(versionResult: .success(testExpectedVersion))
    let installer = HelperInstaller(service: service, staleDetector: staleDetector, label: "com.khr898.ntfsmac.helper", expectedVersion: testExpectedVersion, staleCheckTimeoutNanoseconds: 50_000_000, installedHelperMatchesApp: { false })

    await installer.installIfNeeded()

    #expect(service.blessCallCount == 1, "a different helper build is replaced even if it answers")
}

@Test func theInstalledHelperIsComparedByContent() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("helper-match-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let installed = dir.appendingPathComponent("installed"), bundled = dir.appendingPathComponent("bundled")
    try Data("same".utf8).write(to: installed)
    try Data("same".utf8).write(to: bundled)
    #expect(HelperInstaller.helperFilesMatch(installed: installed, bundled: bundled) == true)

    try Data("other".utf8).write(to: bundled)
    #expect(HelperInstaller.helperFilesMatch(installed: installed, bundled: bundled) == false)

    #expect(HelperInstaller.helperFilesMatch(installed: dir.appendingPathComponent("missing"), bundled: bundled) == nil,
            "unreadable means unknown, so the version check decides")
}
