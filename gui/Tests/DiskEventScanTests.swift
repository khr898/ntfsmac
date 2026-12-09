import Foundation
import Testing
import HelperShared
@testable import NtfsmacGUI

// T15: drive scans are driven by DiskArbitration events, not a timer. Hidden popover → no timer
// scans at all (even with a mount active); visible → a 15 s safety-net timer that is skipped
// while every listed drive is already mounted. Real `anylinuxfs list` output is not needed here:
// the fake runner only counts calls (each scan = 2 calls: `list --microsoft` + `list --linux`).

private let eventScanOutput = """
/dev/disk4 (external, physical):
   #:                       TYPE NAME                    SIZE       IDENTIFIER
   0:      GUID_partition_scheme                        *500.1 GB   disk4
   1:                       ntfs My Drive                500.0 GB   disk4s2
"""

private final class CountingListRunner: PrivilegedCommandRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var calls: Int { lock.withLock { count } }
    func run(_ executablePath: String, _ arguments: [String]) -> CommandResult {
        lock.withLock { count += 1 }
        return CommandResult(output: eventScanOutput, exitCode: 0)
    }
    func runPipingStdin(_ input: String, to executablePath: String, _ arguments: [String]) -> CommandResult {
        CommandResult(output: "", exitCode: 0)
    }
}

private final class FakeDiskEvents: DiskEventMonitoring, @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable () -> Void)?
    private(set) var startCount = 0
    func start(onChange: @escaping @Sendable () -> Void) {
        lock.withLock {
            handler = onChange
            startCount += 1
        }
    }
    func stop() { lock.withLock { handler = nil } }
    func fire() { lock.withLock { handler }?() }
}

@MainActor
private func waitUntil(timeout: Duration = .seconds(2), _ condition: () -> Bool) async {
    let clock = ContinuousClock()
    let deadline = clock.now + timeout
    while !condition() && clock.now < deadline {
        try? await Task.sleep(for: .milliseconds(5))
    }
}

/// Waits until the call count has stopped changing for 100 ms (an in-flight scan has finished).
@MainActor
private func settledCalls(_ runner: CountingListRunner) async -> Int {
    var last = runner.calls
    for _ in 0..<40 {
        try? await Task.sleep(for: .milliseconds(100))
        if runner.calls == last { return last }
        last = runner.calls
    }
    return last
}

@MainActor
private func makeScanner(_ runner: CountingListRunner, _ events: FakeDiskEvents, debounce: Duration = .milliseconds(40)) -> DriveScanner {
    DriveScanner(runner: runner, anylinuxfsPath: "/stub/anylinuxfs", diskEvents: events, debounceInterval: debounce)
}

@MainActor
@Test func hiddenPopoverWithActiveMountRunsNoTimerScans() async {
    let runner = CountingListRunner()
    let events = FakeDiskEvents()
    let scanner = makeScanner(runner, events)
    scanner.mountedDeviceIDs = ["disk4s2"]
    scanner.startPolling(interval: .milliseconds(10))
    await waitUntil { runner.calls == 2 }
    #expect(runner.calls == 2) // the one launch scan

    try? await Task.sleep(for: .milliseconds(250))
    #expect(runner.calls == 2) // 25 timer periods later: still nothing
    scanner.stopPolling()
}

@MainActor
@Test func diskEventsAreDebouncedIntoExactlyOneScan() async {
    let runner = CountingListRunner()
    let events = FakeDiskEvents()
    let scanner = makeScanner(runner, events, debounce: .milliseconds(250))
    scanner.startPolling(interval: .seconds(15))
    await waitUntil { runner.calls == 2 }
    #expect(events.startCount == 1)

    events.fire()
    events.fire()
    events.fire()
    await waitUntil { runner.calls >= 4 }
    #expect(await settledCalls(runner) == 4)
    scanner.stopPolling()
}

@MainActor
@Test func visiblePopoverRescansOnTimerUntilEveryDriveIsMounted() async {
    let runner = CountingListRunner()
    let events = FakeDiskEvents()
    let scanner = makeScanner(runner, events)
    scanner.isPopoverVisible = true
    scanner.startPolling(interval: .milliseconds(20))
    await waitUntil { runner.calls >= 6 }
    #expect(runner.calls >= 6) // timer keeps scanning while disk4s2 is unmounted

    scanner.mountedDeviceIDs = ["disk4s2"]
    let settled = await settledCalls(runner) // let an in-flight tick finish
    try? await Task.sleep(for: .milliseconds(200))
    #expect(runner.calls == settled) // every listed drive mounted, no event → timer skips

    events.fire()
    await waitUntil { runner.calls > settled }
    #expect(await settledCalls(runner) == settled + 2) // a disk event still forces a scan
    scanner.stopPolling()
}

@MainActor
@Test func visibleTimerScansAtMostOncePerInterval() async {
    let runner = CountingListRunner()
    let events = FakeDiskEvents()
    let scanner = makeScanner(runner, events)
    scanner.isPopoverVisible = true
    let clock = ContinuousClock()
    let start = clock.now
    scanner.startPolling(interval: .milliseconds(100))
    let callsPerScan = 2 // one scan = two `run` calls on the runner
    // The timer does tick (launch scan + at least one more), however busy the machine is...
    await waitUntil(timeout: .seconds(10)) { runner.calls >= 2 * callsPerScan }
    #expect(runner.calls >= 2 * callsPerScan)
    // ...but never faster than once per interval: measured against the time that really
    // passed, not an assumed sleep, so a slow machine can't fail it.
    try? await Task.sleep(for: .milliseconds(300))
    let elapsedMs = (clock.now - start) / .milliseconds(1)
    let ceiling = (Int(elapsedMs / 100) + 2) * callsPerScan // ticks that fit, + launch scan, + one in flight
    #expect(runner.calls <= ceiling, "\(runner.calls) scans in \(Int(elapsedMs)) ms")
    scanner.stopPolling()
}

@MainActor
@Test func hidingThePopoverStopsTheTimer() async {
    let runner = CountingListRunner()
    let events = FakeDiskEvents()
    let scanner = makeScanner(runner, events)
    scanner.isPopoverVisible = true
    scanner.startPolling(interval: .milliseconds(20))
    await waitUntil { runner.calls >= 4 }
    scanner.setPopoverVisible(false)
    let settled = await settledCalls(runner)
    try? await Task.sleep(for: .milliseconds(200))
    #expect(runner.calls == settled)
    scanner.stopPolling()
}

@MainActor
@Test func diskEventsWhileSuspendedForAMountDoNotScanUntilPollingResumes() async {
    let runner = CountingListRunner()
    let events = FakeDiskEvents()
    let scanner = makeScanner(runner, events)
    scanner.startPolling(interval: .seconds(15))
    await waitUntil { runner.calls == 2 }

    // Mount in progress: anylinuxfs holds a single-instance lock, so no list may run now.
    scanner.stopPolling()
    events.fire()
    try? await Task.sleep(for: .milliseconds(150))
    #expect(runner.calls == 2)

    scanner.startPolling(interval: .seconds(15))
    await waitUntil { runner.calls == 4 }
    #expect(runner.calls == 4) // resuming scans immediately, once
    #expect(events.startCount == 1) // the DA session is registered only once
    scanner.stopPolling()
}

@MainActor
@Test func manualRefreshScansImmediatelyEvenWithoutEvents() async {
    let runner = CountingListRunner()
    let events = FakeDiskEvents()
    let scanner = makeScanner(runner, events)
    await scanner.refresh()
    #expect(runner.calls == 2)
    #expect(scanner.drives.map(\.identifier) == ["disk4s2"])
}

@Test func mountReconcileIntervalIsSlowWhileHiddenEvenWithMounts() {
    #expect(MountController.reconcileInterval(popoverVisible: true, hasMounts: false, inFlight: false) == .seconds(5))
    #expect(MountController.reconcileInterval(popoverVisible: false, hasMounts: true, inFlight: false) == .seconds(30))
    #expect(MountController.reconcileInterval(popoverVisible: false, hasMounts: false, inFlight: false) == .seconds(60))
    #expect(MountController.reconcileInterval(popoverVisible: false, hasMounts: true, inFlight: true) == .seconds(5))
}
