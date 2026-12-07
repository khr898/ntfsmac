import Foundation
import HelperShared
import os.log

private let helperClientLog = Logger(subsystem: "com.khr898.ntfsmac", category: "HelperClient")

public enum HelperClientError: Error {
    case invalidDevice(String)
    case invalidUnmountTarget(String)
    case helper(String)
    case decode
    case proxyUnavailable
}

/// Every privileged action the GUI takes routes through here — never a raw `sudo` shell-out
/// (L5). Validates locally first (fast UX feedback) but the helper is the real gate: it
/// re-validates independently and this client never assumes its own check was sufficient.
/// `@MainActor`: every real caller (`MountController`/`RemountController` via the `@MainActor`
/// `HelperMounting` protocol, `PopoverContentView`'s Quit-time `teardown()`) already only ever
/// calls this from the main actor — making that explicit satisfies Swift 6 strict concurrency
/// without an `@unchecked Sendable` escape hatch.
@MainActor
public final class HelperClient: Sendable {
    // `nonisolated(unsafe)`: all access goes through `checkOutConnection()`/`checkIn` or the invalidation
    // handler, both guarded by `connectionLock`.
    //
    // The connection is intentionally lazy. Creating/resuming it in `init` races first-run
    // SMJobBless: the app constructs its clients before the helper exists, leaving their first
    // real request attached to a failed bootstrap connection. The user then sees "couldn't
    // communicate with helper" immediately after authorizing a successful install. Creating it
    // at the first privileged request removes that race; an invalidated connection is still
    // rebuilt on the following call.
    private nonisolated(unsafe) var connection: NSXPCConnection?
    private nonisolated(unsafe) var callsInFlight = 0
    private let connectionLock = NSLock()
    private let machServiceName: String
    private let connectionFactory: @Sendable (String) -> NSXPCConnection
    /// Per-operation authorization (T12a / D2): every mutating call asks for its own approval.
    private let authorizer: any OperationAuthorizing

    public init(machServiceName: String = helperMachServiceName) {
        self.machServiceName = machServiceName
        self.connectionFactory = Self.makeConnection(machServiceName:)
        self.authorizer = OperationAuthorizer(prepare: { await Self.pingHelper(machServiceName: machServiceName) })
        self.connection = nil
    }

    init(
        machServiceName: String,
        connectionFactory: @escaping @Sendable (String) -> NSXPCConnection,
        authorizer: (any OperationAuthorizing)? = nil
    ) {
        self.machServiceName = machServiceName
        self.connectionFactory = connectionFactory
        self.authorizer = authorizer ?? OperationAuthorizer(prepare: { await Self.pingHelper(machServiceName: machServiceName) })
        self.connection = nil
    }

    deinit {
        connection?.invalidate()
    }

    private nonisolated static func makeConnection(machServiceName: String) -> NSXPCConnection {
        let connection = NSXPCConnection(machServiceName: machServiceName, options: .privileged)
        connection.remoteObjectInterface = makeHelperXPCInterface()
        connection.resume()
        return connection
    }

    /// Launches the on-demand helper (it defines the authorization rights at startup) by asking
    /// for its version on a throwaway connection. Bounded: a missing helper errors out quickly.
    private nonisolated static func pingHelper(machServiceName: String) async {
        let connection = makeConnection(machServiceName: machServiceName)
        defer { connection.invalidate() }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let once = ResumeOnce(continuation)
            guard let proxy = connection.remoteObjectProxyWithErrorHandler({ _ in once.resume() }) as? HelperXPCProtocol else {
                once.resume()
                return
            }
            proxy.version { _ in once.resume() }
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) { once.resume() }
        }
    }

    // Runs on XPC's own queue, not the main actor (same as `call()`/`version()` below). Clear only
    // the connection that actually invalidated: a delayed callback from an old connection must
    // not discard a newer replacement.
    private nonisolated func wireInvalidationHandler(on connection: NSXPCConnection) {
        connection.invalidationHandler = { [weak self, weak connection] in
            guard let self, let connection else { return }
            helperClientLog.notice("XPC connection invalidated — will rebuild on next call")
            self.connectionLock.lock()
            if self.connection === connection {
                self.connection = nil
            }
            self.connectionLock.unlock()
        }
    }

    // `connectionLock`-guarded so construction and invalidation cannot race over which connection
    // is current. Nothing is created until the first actual helper request.
    //
    // T12c: the connection is shared by overlapping calls but dropped as soon as none is in
    // flight, so the on-demand root helper sees it close and can exit when idle (launchd
    // relaunches it on the next call). Every `checkOutConnection()` is paired with `checkIn`.
    private nonisolated func checkOutConnection() -> NSXPCConnection {
        connectionLock.lock()
        defer { connectionLock.unlock() }
        callsInFlight += 1
        if let connection {
            return connection
        }
        let newConnection = connectionFactory(machServiceName)
        connection = newConnection
        wireInvalidationHandler(on: newConnection)
        return newConnection
    }

    private nonisolated func checkIn(_ used: NSXPCConnection) {
        connectionLock.lock()
        callsInFlight -= 1
        var idle: NSXPCConnection?
        if callsInFlight == 0, connection === used {
            connection = nil
            idle = used
        }
        connectionLock.unlock()
        idle?.invalidate()
    }

    // `nonisolated`: NSXPCConnection invokes both this and the error handler below from its own
    // internal XPC dispatch queue, never the main actor — a plain method on this `@MainActor`
    // class would otherwise be implicitly main-actor-isolated, and Swift's runtime actor check
    // (`dispatch_assert_queue`) traps (SIGTRAP) the moment it's actually invoked off-main-thread.
    // Confirmed by crashing this exact way live this session (`ntfsmac-gui-...ips`: `closure #1 in
    // closure #1 in HelperClient.call(_:)` -> `_swift_task_checkIsolatedSwift` ->
    // `dispatch_assert_queue_fail`, on the `NSXPCConnection.m-user...helper` queue) after adding a
    // real (non-no-op) error handler without also keeping this nonisolated.
    private nonisolated func decode(_ data: Data?, _ error: String?) throws -> CommandResult {
        if let error { throw HelperClientError.helper(error) }
        guard let data, let result = try? JSONDecoder().decode(CommandResult.self, from: data) else {
            throw HelperClientError.decode
        }
        return result
    }

    // ponytail: this used to be `proxy() throws -> HelperXPCProtocol` with a no-op
    // `remoteObjectProxyWithErrorHandler({ _ in })` — confirmed live (this session) that any real
    // XPC-level failure (stale connection after the helper gets reinstalled/replaced while the GUI
    // is already running) silently drops the completion reply forever: the continuation below is
    // never resumed, so the caller hangs indefinitely with no error and no timeout. Apple's docs
    // guarantee the reply block and this error handler are mutually exclusive per call, so wiring
    // the error handler to reject the same continuation the reply block resolves is safe (no
    // double-resume) and turns every silent hang into a real thrown error.
    private nonisolated func call(_ body: @escaping @Sendable (HelperXPCProtocol, @escaping @Sendable (Data?, String?) -> Void) -> Void) async throws -> CommandResult {
        let connection = checkOutConnection()
        defer { checkIn(connection) }
        return try await withCheckedThrowingContinuation { continuation in
            guard let proxy = connection.remoteObjectProxyWithErrorHandler({ error in
                continuation.resume(throwing: HelperClientError.helper(error.localizedDescription))
            }) as? HelperXPCProtocol else {
                continuation.resume(throwing: HelperClientError.proxyUnavailable)
                return
            }
            body(proxy) { data, error in
                do {
                    continuation.resume(returning: try self.decode(data, error))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// One approval sheet, one XPC call, then the authorization is destroyed — on success,
    /// failure, throw or task cancellation alike.
    private nonisolated func authorizedCall(
        _ operations: [PrivilegedOperation],
        _ body: @escaping @Sendable (HelperXPCProtocol, Data, @escaping @Sendable (Data?, String?) -> Void) -> Void
    ) async throws -> CommandResult {
        let grant = try await authorizer.acquire(operations)
        defer { grant.release() }
        return try await call { proxy, reply in body(proxy, grant.externalForm, reply) }
    }

    public func mount(device: String, driver: FsDriver, mountPoint: String? = nil, readOnly: Bool = false, performance: Bool = false, recoveryKey: String? = nil) async throws -> CommandResult {
        guard validateDevice(device) else { throw HelperClientError.invalidDevice(device) }
        return try await authorizedCall([.mount]) { proxy, auth, reply in
            proxy.mount(device: device, driver: driver.rawValue, mountPoint: mountPoint, readOnly: readOnly, performance: performance, recoveryKey: recoveryKey, authorization: auth, reply: reply)
        }
    }

    public func unmount(target: String) async throws -> CommandResult {
        guard isValidUnmountTarget(target) else { throw HelperClientError.invalidUnmountTarget(target) }
        return try await authorizedCall([.unmount]) { proxy, auth, reply in proxy.unmount(target: target, authorization: auth, reply: reply) }
    }

    /// Several drives (Unmount all / Quit): one approval for the whole batch.
    public func unmountAll(targets: [String]) async throws -> CommandResult {
        if let bad = targets.first(where: { !isValidUnmountTarget($0) }) { throw HelperClientError.invalidUnmountTarget(bad) }
        return try await authorizedCall([.unmount]) { proxy, auth, reply in proxy.unmountAll(targets: targets, authorization: auth, reply: reply) }
    }

    /// Uninstall is one user action that needs two rights: one sheet covers both, each right is
    /// still single-use in the helper. Release the grant after `uninstallHelper(using:)`.
    public func authorizeUninstall() async throws -> OperationGrant {
        try await authorizer.acquire([.remove, .uninstall])
    }

    public func removeDependencies(using grant: OperationGrant) async throws -> CommandResult {
        try await call { proxy, reply in proxy.removeDependencies(authorization: grant.externalForm, reply: reply) }
    }

    public func uninstallHelper(using grant: OperationGrant) async throws -> CommandResult {
        try await call { proxy, reply in proxy.uninstallHelper(authorization: grant.externalForm, reply: reply) }
    }

    /// Clears a helper left by an *older* build (stale hash) through its old, unauthenticated
    /// selector, so upgrading doesn't add a password sheet before SMJobBless's own. The current
    /// helper doesn't export that selector, so this can't remove a current helper.
    public nonisolated func uninstallStaleHelper() async throws -> CommandResult {
        let connection = NSXPCConnection(machServiceName: machServiceName, options: .privileged)
        connection.remoteObjectInterface = NSXPCInterface(with: LegacyHelperUninstallXPCProtocol.self)
        connection.resume()
        defer { connection.invalidate() }
        return try await withCheckedThrowingContinuation { continuation in
            guard let proxy = connection.remoteObjectProxyWithErrorHandler({ error in
                continuation.resume(throwing: HelperClientError.helper(error.localizedDescription))
            }) as? LegacyHelperUninstallXPCProtocol else {
                continuation.resume(throwing: HelperClientError.proxyUnavailable)
                return
            }
            proxy.uninstallHelper { data, error in
                do { continuation.resume(returning: try self.decode(data, error)) }
                catch { continuation.resume(throwing: error) }
            }
        }
    }

    /// GUI Quit's final call after `unmount`/`teardown`: asks the privileged launchd helper to
    /// `exit(0)` itself so it doesn't linger as root after the app closes (Activity Monitor can't
    /// kill it without sudo). The helper replies before self-terminating, so this await returns
    /// cleanly — the connection dropping immediately after is expected, not an error.
    public func exitHelper() async throws -> CommandResult {
        try await call { proxy, reply in proxy.exitHelper(reply: reply) }
    }

    public func stageCLI(installScriptPath: String) async throws -> CommandResult {
        try await authorizedCall([.install]) { proxy, auth, reply in
            proxy.stageCLI(installScriptPath: installScriptPath, authorization: auth, reply: reply)
        }
    }

    public func listDrives() async throws -> CommandResult {
        try await call { proxy, reply in proxy.listDrives(reply: reply) }
    }

    /// Read-only per-session security status. A helper too old to implement this selector fails
    /// through `call()`'s error handler and throws; callers show `.unknown`, never a crash.
    public func securityStatus(device: String) async throws -> CommandResult {
        guard validateDevice(device) else { throw HelperClientError.invalidDevice(device) }
        return try await call { proxy, reply in proxy.securityStatus(device: device, reply: reply) }
    }

    /// Bare string reply, not a `CommandResult` — `version` never runs a shell command, so
    /// there's no exit code/output to wrap. Same error-handler-rejects-the-continuation wiring
    /// as `call()`, so a stale/unresponsive helper (the exact case this method exists to detect)
    /// throws instead of hanging. `nonisolated`, same reason `call()` above is: `NSXPCConnection`
    /// invokes the error handler and reply closure from its own internal dispatch queue, never
    /// the main actor — omitting this traps (`dispatch_assert_queue_fail`) the moment a real XPC
    /// callback actually fires off-main (confirmed live: this exact omission SIGTRAP'd
    /// `PopoverStateRenderTests`, which constructs `CLIAutoStager`/`HelperClient` for real).
    public nonisolated func version() async throws -> String {
        let connection = checkOutConnection()
        defer { checkIn(connection) }
        return try await withCheckedThrowingContinuation { continuation in
            guard let proxy = connection.remoteObjectProxyWithErrorHandler({ error in
                continuation.resume(throwing: HelperClientError.helper(error.localizedDescription))
            }) as? HelperXPCProtocol else {
                continuation.resume(throwing: HelperClientError.proxyUnavailable)
                return
            }
            proxy.version { versionHash in
                if let versionHash {
                    continuation.resume(returning: versionHash)
                } else {
                    continuation.resume(throwing: HelperClientError.decode)
                }
            }
        }
    }

    public nonisolated func checkFDA() async throws -> Bool {
        let connection = checkOutConnection()
        defer { checkIn(connection) }
        return try await withCheckedThrowingContinuation { continuation in
            guard let proxy = connection.remoteObjectProxyWithErrorHandler({ error in
                continuation.resume(throwing: HelperClientError.helper(error.localizedDescription))
            }) as? HelperXPCProtocol else {
                continuation.resume(throwing: HelperClientError.proxyUnavailable)
                return
            }
            proxy.checkFDA { granted in
                continuation.resume(returning: granted)
            }
        }
    }
}

/// Resumes a continuation at most once (ping: reply, error handler and timeout all race).
private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    init(_ continuation: CheckedContinuation<Void, Never>) { self.continuation = continuation }
    func resume() {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume()
    }
}
