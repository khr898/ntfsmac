import Foundation

/// Ends the root helper once nobody needs it (T12c: no resident root process).
///
/// launchd starts the helper on demand when the GUI connects to its Mach service (the job has no
/// `KeepAlive`/`RunAtLoad`), so exiting while idle costs nothing: the next connection relaunches
/// it. "Idle" means no open XPC connection and no privileged command running, continuously for
/// `idleSeconds`. Mounted drives don't need the helper — the VM lives in the `anylinuxfs` process.
public final class HelperIdleTracker: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.khr898.ntfsmac.helper.idle")
    private let idleSeconds: TimeInterval
    private let onIdle: @Sendable () -> Void
    private var connections = 0
    private var busy = 0
    private var generation = 0

    /// Arms the timer immediately: launchd only starts us for a connection, and if that one is
    /// refused the helper should still go away.
    public init(idleSeconds: TimeInterval = 15, onIdle: @escaping @Sendable () -> Void) {
        self.idleSeconds = idleSeconds
        self.onIdle = onIdle
        queue.sync { rearm() }
    }

    public func connectionOpened() { queue.sync { connections += 1; generation += 1 } }
    public func connectionClosed() { queue.sync { connections = max(0, connections - 1); rearm() } }
    public func workStarted() { queue.sync { busy += 1; generation += 1 } }
    public func workFinished() { queue.sync { busy = max(0, busy - 1); rearm() } }

    // Must run on `queue`. Any later activity bumps `generation`, cancelling this countdown.
    private func rearm() {
        generation += 1
        guard connections == 0, busy == 0 else { return }
        let armed = generation
        queue.asyncAfter(deadline: .now() + idleSeconds) { [self] in
            guard armed == generation, connections == 0, busy == 0 else { return }
            onIdle()
        }
    }
}

/// Marks the tracker busy for the whole of every privileged command, so the helper never exits
/// under a running mount/unmount even if the GUI's connection has already gone.
public struct IdleTrackingRunner: PrivilegedCommandRunning {
    let base: any PrivilegedCommandRunning
    let tracker: HelperIdleTracker

    public init(base: any PrivilegedCommandRunning, tracker: HelperIdleTracker) {
        self.base = base
        self.tracker = tracker
    }

    private func tracked(_ body: () -> CommandResult) -> CommandResult {
        tracker.workStarted()
        defer { tracker.workFinished() }
        return body()
    }

    public func run(_ executablePath: String, _ arguments: [String]) -> CommandResult {
        tracked { base.run(executablePath, arguments) }
    }

    public func run(_ executablePath: String, _ arguments: [String], timeout: TimeInterval) -> CommandResult {
        tracked { base.run(executablePath, arguments, timeout: timeout) }
    }

    public func runPipingStdin(_ input: String, to executablePath: String, _ arguments: [String]) -> CommandResult {
        tracked { base.runPipingStdin(input, to: executablePath, arguments) }
    }
}
