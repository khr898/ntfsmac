import DiskArbitration
import Foundation

/// Tells the drive scanner when the set of disks may have changed (T15). Plugging or unplugging a
/// drive is the only thing that changes what `anylinuxfs list` returns, so the scanner rescans on
/// these events instead of on a timer.
public protocol DiskEventMonitoring: AnyObject, Sendable {
    /// Starts delivering events. `onChange` runs on a private queue, never the main thread.
    func start(onChange: @escaping @Sendable () -> Void)
    func stop()
}

/// DiskArbitration observer: unprivileged, no entitlement, read-only. Matches every disk (whole
/// media and partitions) for "appeared" and "disappeared".
///
/// C interop note: DiskArbitration takes plain C function pointers, which can't capture Swift
/// state. So the callbacks below are capture-free closures (`@convention(c)`), and `self` travels
/// through DA's `context` pointer as an unretained raw pointer. That is safe because `stop()`
/// (also called from `deinit`) unregisters both callbacks and detaches the queue before `self`
/// can go away, and every callback runs on `queue`, the same queue that guards `handler`.
///
/// When a session is first scheduled, DA reports every disk that already exists as "appeared".
/// After debouncing that is at most one extra scan at launch, which is accepted here.
public final class DiskArbitrationEventMonitor: DiskEventMonitoring, @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.khr898.ntfsmac.disk-events")
    private var session: DASession?
    private var handler: (@Sendable () -> Void)?

    private static let appeared: DADiskAppearedCallback = { _, context in
        guard let context else { return }
        Unmanaged<DiskArbitrationEventMonitor>.fromOpaque(context).takeUnretainedValue().handler?()
    }

    private static let disappeared: DADiskDisappearedCallback = { _, context in
        guard let context else { return }
        Unmanaged<DiskArbitrationEventMonitor>.fromOpaque(context).takeUnretainedValue().handler?()
    }

    public init() {}

    deinit {
        stop()
    }

    public func start(onChange: @escaping @Sendable () -> Void) {
        queue.sync {
            handler = onChange
            guard session == nil, let newSession = DASessionCreate(kCFAllocatorDefault) else { return }
            let context = Unmanaged.passUnretained(self).toOpaque()
            DARegisterDiskAppearedCallback(newSession, nil, Self.appeared, context)
            DARegisterDiskDisappearedCallback(newSession, nil, Self.disappeared, context)
            DASessionSetDispatchQueue(newSession, queue)
            session = newSession
        }
    }

    public func stop() {
        queue.sync {
            guard let session else { return }
            let context = Unmanaged.passUnretained(self).toOpaque()
            DAUnregisterCallback(session, unsafeBitCast(Self.appeared, to: UnsafeMutableRawPointer.self), context)
            DAUnregisterCallback(session, unsafeBitCast(Self.disappeared, to: UnsafeMutableRawPointer.self), context)
            DASessionSetDispatchQueue(session, nil)
            self.session = nil
            handler = nil
        }
    }
}
