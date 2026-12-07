import Foundation
import Testing
import HelperShared
@testable import NtfsmacGUI

private final class ConnectionFactoryProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var storedCallCount = 0

    var callCount: Int {
        lock.withLock { storedCallCount }
    }

    func makeConnection(machServiceName: String) -> NSXPCConnection {
        lock.withLock { storedCallCount += 1 }
        return NSXPCConnection(machServiceName: machServiceName, options: .privileged)
    }
}

@MainActor
@Test func helperClientDoesNotConnectBeforeTheFirstPrivilegedRequest() {
    let probe = ConnectionFactoryProbe()
    let client = HelperClient(
        machServiceName: "com.khr898.ntfsmac.tests.lazy-helper",
        connectionFactory: probe.makeConnection(machServiceName:)
    )

    #expect(probe.callCount == 0, "constructing the app before first-run install must not bootstrap XPC")
    withExtendedLifetime(client) {}
    #expect(probe.callCount == 0)
}

/// Serves `version` over an anonymous listener and counts server-side connection closes.
private final class AnonymousHelperServer: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    let listener = NSXPCListener.anonymous()
    private let lock = NSLock()
    private var storedClosed = 0
    var closed: Int { lock.withLock { storedClosed } }

    override init() {
        super.init()
        listener.delegate = self
        listener.resume()
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = makeHelperXPCInterface()
        connection.exportedObject = HelperService(runner: NoCommandRunner())
        connection.invalidationHandler = { [weak self] in self?.lock.withLock { self?.storedClosed += 1 } }
        connection.resume()
        return true
    }
}

private struct NoCommandRunner: PrivilegedCommandRunning {
    func run(_ executablePath: String, _ arguments: [String]) -> CommandResult { CommandResult(output: "", exitCode: 1) }
    func runPipingStdin(_ input: String, to executablePath: String, _ arguments: [String]) -> CommandResult {
        CommandResult(output: "", exitCode: 1)
    }
}

@MainActor
@Test func helperClientReleasesItsConnectionWhenNoCallIsInFlight() async throws {
    let server = AnonymousHelperServer()
    let probe = ConnectionFactoryProbe()
    let endpoint = server.listener.endpoint
    let client = HelperClient(
        machServiceName: "unused",
        connectionFactory: { name in
            _ = probe.makeConnection(machServiceName: name)
            let connection = NSXPCConnection(listenerEndpoint: endpoint)
            connection.remoteObjectInterface = makeHelperXPCInterface()
            connection.resume()
            return connection
        }
    )

    _ = try await client.version()
    for _ in 0..<50 where server.closed < 1 { try await Task.sleep(nanoseconds: 20_000_000) }
    #expect(server.closed == 1, "the helper must see the connection close so it can exit when idle")

    _ = try await client.version()
    #expect(probe.callCount == 2, "the next call opens a fresh connection")
}
