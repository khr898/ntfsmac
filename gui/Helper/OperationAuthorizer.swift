import Foundation
import Security
import HelperShared

// GUI half of per-operation authorization (T12a / D2). See helper/OperationAuthorization.swift for
// the whole scheme. Here: ask macOS for the right(s) one user action needs (macOS shows its own
// password / Touch ID sheet), hand the helper the authorization's external form, and destroy the
// authorization as soon as the action is over — never cached, never reused for the next action.

public enum OperationAuthorizationError: Error, Equatable, Sendable {
    /// The user dismissed the system sheet. Callers treat this as "nothing happened", not a failure.
    case cancelled
    case denied(OSStatus)
}

/// One user action's authorization. `release()` destroys the rights; it is idempotent and also
/// runs on deinit, so a forgotten release can't leave a usable authorization behind.
public final class OperationGrant: @unchecked Sendable {
    public let externalForm: Data
    private let lock = NSLock()
    private var releaseAction: (() -> Void)?

    public init(externalForm: Data, release: @escaping () -> Void) {
        self.externalForm = externalForm
        self.releaseAction = release
    }

    public func release() {
        lock.lock()
        let action = releaseAction
        releaseAction = nil
        lock.unlock()
        action?()
    }

    deinit { release() }
}

public protocol OperationAuthorizing: Sendable {
    /// Shows the system authorization sheet for exactly these operations' rights.
    func acquire(_ operations: [PrivilegedOperation]) async throws -> OperationGrant
}

/// Seam over the Authorization Services calls so tests can count acquire/destroy without a sheet.
public protocol AuthorizationBackend: Sendable {
    func rightExists(_ rightName: String) -> Bool
    /// Blocking; may show UI. Returns the external form and a closure that destroys the rights.
    func acquire(rightNames: [String]) throws -> (externalForm: Data, destroy: @Sendable () -> Void)
}

/// First setup's one exception to "a fresh approval per action": the approval the user just gave
/// to install the helper is handed to the setup step that runs right after it, so first setup asks
/// for the password once instead of twice.
///
/// Bounded on purpose: it holds at most one approval, only the `.install` action alone can take
/// it, it can be taken once (the taker then owns and destroys it), and it is destroyed unclaimed
/// after `lifetime`. macOS still decides: the helper's rule accepts a credential at most
/// `PrivilegedOperation.credentialTimeout` seconds old, so a late setup step simply asks again.
public final class SetupApprovalCarryOver: @unchecked Sendable {
    public static let shared = SetupApprovalCarryOver()
    /// Shorter than the rule's 30 s credential timeout, so a carried approval is never stale.
    public static let lifetime: TimeInterval = 25

    private let lock = NSLock()
    private var held: (ref: AuthorizationRef, depositedAt: Date)?
    private let free: @Sendable (AuthorizationRef) -> Void
    private let now: @Sendable () -> Date
    private let scheduleExpiry: Bool
    private let lifetime: TimeInterval

    init(
        free: @escaping @Sendable (AuthorizationRef) -> Void = { AuthorizationFree($0, [.destroyRights]) },
        now: @escaping @Sendable () -> Date = Date.init,
        scheduleExpiry: Bool = true,
        lifetime: TimeInterval = SetupApprovalCarryOver.lifetime
    ) {
        self.free = free
        self.now = now
        self.scheduleExpiry = scheduleExpiry
        self.lifetime = lifetime
    }

    /// Keeps the install approval for the setup step; replaces (and destroys) any older one.
    public func deposit(_ ref: AuthorizationRef) {
        let previous: AuthorizationRef? = lock.withLock {
            let old = held?.ref
            held = (ref, now())
            return old
        }
        if let previous { free(previous) }
        guard scheduleExpiry else { return }
        nonisolated(unsafe) let deposited = ref
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + lifetime) { [weak self] in
            self?.discard(ifStill: deposited)
        }
    }

    /// The install approval, once, and only for the setup step itself. The caller owns it after.
    public func take(for operations: [PrivilegedOperation]) -> AuthorizationRef? {
        guard operations == [.install] else { return nil }
        let (fresh, stale): (AuthorizationRef?, AuthorizationRef?) = lock.withLock {
            guard let current = held else { return (nil, nil) }
            held = nil
            return now().timeIntervalSince(current.depositedAt) <= lifetime ? (current.ref, nil) : (nil, current.ref)
        }
        if let stale { free(stale) }
        return fresh
    }

    private func discard(ifStill ref: AuthorizationRef) {
        let expired: AuthorizationRef? = lock.withLock {
            guard let current = held, current.ref == ref else { return nil }
            held = nil
            return current.ref
        }
        if let expired { free(expired) }
    }
}

public struct SystemAuthorizationBackend: AuthorizationBackend {
    /// Shows the sheet and acquires the right. Never `.preAuthorize`: for these rights macOS then
    /// returns success with no sheet and no right (kAuthorizationFlagCanNotPreAuthorize).
    public static let copyRightsFlags: AuthorizationFlags = [.interactionAllowed, .extendRights]

    private let setupApproval: SetupApprovalCarryOver

    public init(setupApproval: SetupApprovalCarryOver = .shared) {
        self.setupApproval = setupApproval
    }

    public func rightExists(_ rightName: String) -> Bool {
        AuthorizationRightGet(rightName, nil) == errAuthorizationSuccess
    }

    public func acquire(rightNames: [String]) throws -> (externalForm: Data, destroy: @Sendable () -> Void) {
        // First setup only: reuse the approval just given to install the helper. Asking it for
        // the install right shows no sheet while that credential is fresh, a sheet if it isn't.
        let carried = rightNames == [PrivilegedOperation.install.rightName]
            ? setupApproval.take(for: [.install]) : nil
        var maybeRef: AuthorizationRef? = carried
        if maybeRef == nil {
            guard AuthorizationCreate(nil, nil, [], &maybeRef) == errAuthorizationSuccess else {
                throw OperationAuthorizationError.denied(errAuthorizationInternal)
            }
        }
        guard let ref = maybeRef else {
            throw OperationAuthorizationError.denied(errAuthorizationInternal)
        }
        // The ref is only ever freed once (OperationGrant.release is idempotent), so handing it
        // across threads is safe.
        nonisolated(unsafe) let ownedRef = ref
        let destroy: @Sendable () -> Void = { AuthorizationFree(ownedRef, [.destroyRights]) }

        let names = rightNames.map { strdup($0)! }
        defer { names.forEach { free($0) } }
        var items = names.map { AuthorizationItem(name: $0, valueLength: 0, value: nil, flags: 0) }
        let status = items.withUnsafeMutableBufferPointer { buffer -> OSStatus in
            var rights = AuthorizationRights(count: UInt32(buffer.count), items: buffer.baseAddress)
            return AuthorizationCopyRights(ref, &rights, nil, Self.copyRightsFlags, nil)
        }
        guard status == errAuthorizationSuccess else {
            destroy()
            throw status == errAuthorizationCanceled
                ? OperationAuthorizationError.cancelled
                : OperationAuthorizationError.denied(status)
        }

        var external = AuthorizationExternalForm()
        guard AuthorizationMakeExternalForm(ref, &external) == errAuthorizationSuccess else {
            destroy()
            throw OperationAuthorizationError.denied(errAuthorizationInternal)
        }
        let data = withUnsafeBytes(of: &external) { Data($0) }
        return (data, destroy)
    }
}

public struct OperationAuthorizer: OperationAuthorizing {
    private let backend: any AuthorizationBackend
    /// Runs when a right isn't defined yet: starts the helper (which defines the rights at
    /// launch), so macOS never falls back to its generic, credential-caching default rule.
    private let prepare: @Sendable () async -> Void

    public init(backend: any AuthorizationBackend = SystemAuthorizationBackend(), prepare: @escaping @Sendable () async -> Void) {
        self.backend = backend
        self.prepare = prepare
    }

    public func acquire(_ operations: [PrivilegedOperation]) async throws -> OperationGrant {
        let names = operations.map(\.rightName)
        if names.contains(where: { !backend.rightExists($0) }) {
            await prepare()
        }
        let backend = self.backend
        // The system sheet blocks its calling thread: keep it off the main actor.
        let acquired = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(externalForm: Data, destroy: @Sendable () -> Void), Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                do { continuation.resume(returning: try backend.acquire(rightNames: names)) }
                catch { continuation.resume(throwing: error) }
            }
        }
        return OperationGrant(externalForm: acquired.externalForm, release: acquired.destroy)
    }
}
