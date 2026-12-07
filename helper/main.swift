import Foundation
import Darwin
import HelperShared

// Ignore SIGPIPE so writing to closed child pipes returns EPIPE instead of terminating the daemon.
signal(SIGPIPE, SIG_IGN)

// `--print-tree-hash <dir>`: not part of the XPC service — a build-time-only tool mode so
// `build/package-app.sh` can compute `GeneratedCLIManifest.expectedTreeHashHex` using the exact
// same compiled `computeTreeHash` that `HelperService.stageCLI` later verifies against,
// eliminating any risk of a shell-vs-Swift hashing mismatch. Never reached by the installed
// daemon in normal operation (launchd invokes this binary with no arguments).
if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--print-tree-hash" {
    guard let hash = computeTreeHash(at: URL(fileURLWithPath: CommandLine.arguments[2])) else {
        FileHandle.standardError.write(Data("print-tree-hash: failed to hash \(CommandLine.arguments[2])\n".utf8))
        exit(1)
    }
    print(hash)
    exit(0)
}

final class HelperListenerDelegate: NSObject, NSXPCListenerDelegate {
    // Hash this helper binary once: callers must embed a byte-identical copy (T12b).
    let callerPolicy = ClientCallerPolicy(
        expectedIdentifier: "com.khr898.ntfsmac",
        helperLabel: "com.khr898.ntfsmac.helper",
        runningHelperDigest: Bundle.main.executableURL.flatMap { sha256OfRegularFile($0.resolvingSymlinksInPath()) }
    )

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard callerPolicy.accepts(connection: connection) else {
            return false
        }
        connection.exportedInterface = makeHelperXPCInterface()
        connection.exportedObject = HelperService(runner: IdleTrackingRunner(base: RealCommandRunner(), tracker: idleTracker))
        idleTracker.connectionOpened()
        connection.invalidationHandler = { idleTracker.connectionClosed() }
        connection.resume()
        return true
    }
}

// T12c: no resident root process. Exit 15 s after the last connection closes with no privileged
// command running; launchd relaunches the helper on the next connection.
let idleTracker = HelperIdleTracker(idleSeconds: 15) { exit(0) }

// Define (or repair) the per-operation authorization rights before accepting any caller.
OperationRights.configureAll()

let delegate = HelperListenerDelegate()
let listener = NSXPCListener(machServiceName: helperMachServiceName)
listener.delegate = delegate
listener.resume()
RunLoop.current.run()
