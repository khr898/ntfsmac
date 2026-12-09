import Foundation
import Testing
import HelperShared
@testable import NtfsmacGUI

// T12a: the GUI asks for exactly the rights one action needs, and the authorization never
// outlives that action.

private final class SpyBackend: AuthorizationBackend, @unchecked Sendable {
    private let lock = NSLock()
    var existingRights: Set<String> = Set(PrivilegedOperation.allCases.map(\.rightName))
    var acquireError: Error?
    private(set) var requested: [[String]] = []
    private(set) var destroyed = 0

    func rightExists(_ rightName: String) -> Bool { lock.withLock { existingRights.contains(rightName) } }

    func acquire(rightNames: [String]) throws -> (externalForm: Data, destroy: @Sendable () -> Void) {
        try lock.withLock {
            requested.append(rightNames)
            if let acquireError { throw acquireError }
        }
        return (Data(repeating: 7, count: 32), { [self] in lock.withLock { destroyed += 1 } })
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func increment() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
}

@Test func acquireRequestsExactlyTheNamedRights() async throws {
    let backend = SpyBackend()
    let authorizer = OperationAuthorizer(backend: backend, prepare: {})
    let grant = try await authorizer.acquire([.remove, .uninstall])
    #expect(backend.requested == [["com.khr898.ntfsmac.remove", "com.khr898.ntfsmac.uninstall"]])
    #expect(grant.externalForm.count == 32)
    grant.release()
    #expect(backend.destroyed == 1)
}

@Test func acquireStartsTheHelperFirstWhenARightIsNotDefinedYet() async throws {
    let backend = SpyBackend()
    backend.existingRights = []
    let prepared = Counter()
    let authorizer = OperationAuthorizer(backend: backend, prepare: { prepared.increment() })
    _ = try await authorizer.acquire([.mount])
    #expect(prepared.count == 1)

    let ready = SpyBackend()
    let notNeeded = Counter()
    _ = try await OperationAuthorizer(backend: ready, prepare: { notNeeded.increment() }).acquire([.mount])
    #expect(notNeeded.count == 0)
}

@Test func cancelledSheetSurfacesAsCancelled() async {
    let backend = SpyBackend()
    backend.acquireError = OperationAuthorizationError.cancelled
    await #expect(throws: OperationAuthorizationError.cancelled) {
        _ = try await OperationAuthorizer(backend: backend, prepare: {}).acquire([.mount])
    }
}

@Test func grantReleaseIsIdempotentAndHappensOnDeinit() {
    let counter = Counter()
    let grant = OperationGrant(externalForm: Data(count: 32)) { counter.increment() }
    grant.release()
    grant.release()
    #expect(counter.count == 1)

    let deinitCounter = Counter()
    do {
        _ = OperationGrant(externalForm: Data(count: 32)) { deinitCounter.increment() }
    }
    #expect(deinitCounter.count == 1)
}

private struct SpyAuthorizer: OperationAuthorizing {
    let backend: SpyBackend
    func acquire(_ operations: [PrivilegedOperation]) async throws -> OperationGrant {
        try await OperationAuthorizer(backend: backend, prepare: {}).acquire(operations)
    }
}

@MainActor
@Test func helperClientDestroysTheAuthorizationWhenTheCallFails() async {
    let backend = SpyBackend()
    let client = HelperClient(
        machServiceName: "com.khr898.ntfsmac.tests.no-such-helper",
        connectionFactory: { name in
            let connection = NSXPCConnection(machServiceName: name, options: .privileged)
            connection.remoteObjectInterface = makeHelperXPCInterface()
            connection.resume()
            return connection
        },
        authorizer: SpyAuthorizer(backend: backend)
    )
    _ = try? await client.unmount(target: "disk2s1")
    _ = try? await client.mount(device: "disk2s1", driver: .ntfs3g)
    _ = try? await client.unmountAll(targets: ["disk2s1", "disk3s1"])
    #expect(backend.requested == [["com.khr898.ntfsmac.unmount"], ["com.khr898.ntfsmac.mount"], ["com.khr898.ntfsmac.unmount"]])
    #expect(backend.destroyed == 3)
}

@MainActor
@Test func helperClientNeverAsksForApprovalForInvalidInput() async {
    let backend = SpyBackend()
    let client = HelperClient(
        machServiceName: "com.khr898.ntfsmac.tests.no-such-helper",
        connectionFactory: { NSXPCConnection(machServiceName: $0, options: .privileged) },
        authorizer: SpyAuthorizer(backend: backend)
    )
    _ = try? await client.mount(device: "disk2s1; rm -rf /", driver: .ntfs3g)
    _ = try? await client.unmountAll(targets: ["disk2s1", "/etc"])
    #expect(backend.requested.isEmpty)
}

// Regression (live, macOS 27): `.preAuthorize` made AuthorizationCopyRights return success at once
// with kAuthorizationFlagCanNotPreAuthorize and no sheet, so the user was never asked and the
// helper rejected the empty grant. The request must prompt and actually acquire the right.
@Test func theSystemRequestPromptsAndAcquiresInsteadOfPreAuthorizing() {
    let flags = SystemAuthorizationBackend.copyRightsFlags
    #expect(flags.contains(.interactionAllowed))
    #expect(flags.contains(.extendRights))
    #expect(!flags.contains(.preAuthorize))
}
