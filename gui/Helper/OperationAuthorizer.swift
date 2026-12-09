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

public struct SystemAuthorizationBackend: AuthorizationBackend {
    /// Shows the sheet and acquires the right. Never `.preAuthorize`: for these rights macOS then
    /// returns success with no sheet and no right (kAuthorizationFlagCanNotPreAuthorize).
    public static let copyRightsFlags: AuthorizationFlags = [.interactionAllowed, .extendRights]

    public init() {}

    public func rightExists(_ rightName: String) -> Bool {
        AuthorizationRightGet(rightName, nil) == errAuthorizationSuccess
    }

    public func acquire(rightNames: [String]) throws -> (externalForm: Data, destroy: @Sendable () -> Void) {
        var maybeRef: AuthorizationRef?
        guard AuthorizationCreate(nil, nil, [], &maybeRef) == errAuthorizationSuccess, let ref = maybeRef else {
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
