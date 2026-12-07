import Foundation
import HelperShared

/// Narrow seam over `HelperClient`'s two uninstall methods, same retroactive-conformance
/// pattern as `HelperMounting` (`MountController.swift`) — `HelperClient` is a concrete class
/// wrapping a real `NSXPCConnection`, no seam of its own to fake in tests.
@MainActor
public protocol HelperUninstalling {
    /// One administrator approval covering both steps below (T12a).
    func authorizeUninstall() async throws -> OperationGrant
    func removeDependencies(using grant: OperationGrant) async throws -> CommandResult
    func uninstallHelper(using grant: OperationGrant) async throws -> CommandResult
}

extension HelperClient: HelperUninstalling {}

public enum HelperUninstallState: Equatable, Sendable {
    case idle
    case removingDependencies
    case removingHelper
    case done(String)
    case failed(String)
}

/// Drives the "Uninstall ntfsmac" flow from Preferences: removes `$installPrefix` + the real
/// user's `~/.anylinuxfs`/logs (`HelperService.removeDependencies`), then un-blesses the
/// privileged helper itself (`HelperService.uninstallHelper`) — always in that order, since
/// `uninstallHelper` makes the mach service disappear and nothing can be requested through it
/// afterward. Once both steps succeed, dragging the .app to Trash leaves no leftovers.
@MainActor
public final class HelperUninstaller: ObservableObject {
    @Published public private(set) var state: HelperUninstallState = .idle

    private let client: any HelperUninstalling
    private let onUninstallComplete: (@MainActor @Sendable () -> Void)?

    public init(
        client: any HelperUninstalling = HelperClient(),
        onUninstallComplete: (@MainActor @Sendable () -> Void)? = nil
    ) {
        self.client = client
        self.onUninstallComplete = onUninstallComplete
    }

    public func uninstallEverything() async {
        guard state != .removingDependencies, state != .removingHelper else { return }

        do {
            let grant: OperationGrant
            do {
                grant = try await client.authorizeUninstall()
            } catch OperationAuthorizationError.cancelled {
                return
            }
            defer { grant.release() }

            state = .removingDependencies
            let depsResult = try await client.removeDependencies(using: grant)
            guard depsResult.exitCode == 0 else {
                state = .failed(depsResult.output)
                return
            }

            state = .removingHelper
            let helperResult = try await client.uninstallHelper(using: grant)
            guard helperResult.exitCode == 0 else {
                state = .failed(helperResult.output)
                return
            }

            state = .done(depsResult.output)
            // Reset user-level TCC permissions and persisted FDA prompt flags so the helper toggle
            // is completely removed from System Settings and no stale state persists.
            let tccProcess = Process()
            tccProcess.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
            tccProcess.arguments = ["reset", "SystemPolicyAllFiles", helperMachServiceName]
            try? tccProcess.run()
            tccProcess.waitUntilExit()

            UserDefaults.standard.removeObject(forKey: "com.khr898.ntfsmac.hasShownInitialFDAPrompt")
            UserDefaults.standard.removeObject(forKey: "com.khr898.ntfsmac.settings.preservePrivateRelay")
            UserDefaults.standard.removeObject(forKey: "com.khr898.ntfsmac.settings.performanceMode")
            onUninstallComplete?()
        } catch {
            state = .failed(MountController.describe(error))
        }
    }
}
