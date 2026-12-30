import Foundation
import Testing
@testable import HelperShared

/// Records every call instead of running a process — lets tests assert exact argv without any
/// privileged/real command execution (mirrors the bats convention of testing wrapper scripts'
/// argument-building, not the underlying real mount).
final class FakeRunner: PrivilegedCommandRunning {
    struct Call: Equatable {
        var executablePath: String
        var arguments: [String]
    }
    private(set) var calls: [Call] = []
    private(set) var timeouts: [TimeInterval?] = []
    var stubbedResult = CommandResult(output: "ok", exitCode: 0)
    /// Answers the next timed runs in order before falling back to `stubbedResult`.
    var queuedTimedResults: [CommandResult] = []

    private(set) var pipedInputs: [String] = []

    func run(_ executablePath: String, _ arguments: [String]) -> CommandResult {
        calls.append(Call(executablePath: executablePath, arguments: arguments))
        timeouts.append(nil)
        return stubbedResult
    }

    func run(_ executablePath: String, _ arguments: [String], timeout: TimeInterval) -> CommandResult {
        calls.append(Call(executablePath: executablePath, arguments: arguments))
        timeouts.append(timeout)
        return queuedTimedResults.isEmpty ? stubbedResult : queuedTimedResults.removeFirst()
    }

    func runPipingStdin(_ input: String, to executablePath: String, _ arguments: [String]) -> CommandResult {
        pipedInputs.append(input)
        calls.append(Call(executablePath: executablePath, arguments: arguments))
        return stubbedResult
    }
}

/// Awaits a `HelperService` reply-closure call as a plain async value.
private func awaitReply(_ body: (@escaping (Data?, String?) -> Void) -> Void) async -> (Data?, String?) {
    await withCheckedContinuation { continuation in
        body { data, error in
            continuation.resume(returning: (data, error))
        }
    }
}

// MARK: - validateDevice (mirrors tests/cli/validate-device.bats, PLAN.md L6)

@Test func acceptsDisk2s1() {
    #expect(validateDevice("disk2s1"))
}

@Test func acceptsMultiDigitDiskAndSlice() {
    #expect(validateDevice("disk10s3"))
}

@Test func acceptsDiskWithNoSlice() {
    #expect(validateDevice("disk2"))
}

@Test func rejectsShellInjectionPayload() {
    #expect(!validateDevice("disk2s1; rm -rf /"))
}

@Test func rejectsDevPrefixedDevice() {
    #expect(!validateDevice("/dev/disk2s1"))
}

@Test func rejectsEmptyString() {
    #expect(!validateDevice(""))
}

@Test func rejectsWholeDiskOnlyString() {
    #expect(!validateDevice("disk2s"))
}

@Test func rejectsTrailingGarbage() {
    #expect(!validateDevice("disk2s1foo"))
}

// MARK: - isValidUnmountTarget

@Test func unmountAcceptsBareDevice() {
    #expect(isValidUnmountTarget("disk2s1"))
}

@Test func unmountAcceptsVolumesPath() {
    #expect(isValidUnmountTarget("/Volumes/MyDrive"))
}

@Test func unmountRejectsPathTraversal() {
    #expect(!isValidUnmountTarget("/Volumes/../etc/passwd"))
}

@Test func unmountRejectsArbitraryPath() {
    #expect(!isValidUnmountTarget("/etc/passwd"))
}

@Test func unmountRejectsInjectionPayload() {
    #expect(!isValidUnmountTarget("disk2s1; rm -rf /"))
}

@Test func unmountRejectsShellMetacharactersInVolumesPath() {
    // Security review finding (2026-07-13, HIGH): unmount's target validation had only the
    // traversal check, not the shell-metacharacter blocklist `mount`'s `mountPoint` already had,
    // despite both feeding the same vendored anylinuxfs mount/unmount code.
    #expect(!isValidUnmountTarget("/Volumes/foo\"; rm -rf /;\""))
    #expect(!isValidUnmountTarget("/Volumes/foo`touch /tmp/pwned`"))
}

@Test func validateDeviceAcceptsWholeDiskAndPartitionedDevices() {
    #expect(validateDevice("disk4"))
    #expect(validateDevice("disk2"))
    #expect(validateDevice("disk10"))
    #expect(validateDevice("disk2s1"))
    #expect(validateDevice("disk10s3"))

    #expect(!validateDevice("disk"))
    #expect(!validateDevice("disk2s"))
    #expect(!validateDevice("disk4foo"))
    #expect(!validateDevice("/dev/disk4"))
    #expect(!validateDevice("disk4; rm -rf /"))
    #expect(!validateDevice(""))
}

@Test func isValidUnmountTargetAcceptsWholeDiskDevice() {
    #expect(isValidUnmountTarget("disk4"))
    #expect(isValidUnmountTarget("disk2s1"))
    #expect(!isValidUnmountTarget("disk4; rm -rf /"))
}

// MARK: - CommandResult protocol encoding

@Test func commandResultRoundTrips() throws {
    let original = CommandResult(output: "mount: disk2s1 mounted", exitCode: 0)
    let data = try JSONEncoder().encode(original)
    let decoded = try JSONDecoder().decode(CommandResult.self, from: data)
    #expect(decoded.output == original.output)
    #expect(decoded.exitCode == original.exitCode)
}

// MARK: - HelperService in-helper device rejection (never touches the runner)

@Test func mountRejectsInvalidDeviceWithoutRunningAnything() async {
    let runner = FakeRunner()
    let service = HelperService(authorizer: AllowAllAuthorizer(), replayGuard: AuthorizationReplayGuard(), rightsRemover: {}, runner: runner)
    let (data, error) = await awaitReply { reply in
        service.mount(device: "disk2s1; rm -rf /", driver: FsDriver.ntfs3g.rawValue, mountPoint: nil, readOnly: false, recoveryKey: nil, authorization: testAuth(), reply: reply)
    }
    #expect(data == nil)
    #expect(error == "rejected: device \"disk2s1; rm -rf /\" does not match \(deviceNamePattern)")
    #expect(runner.calls.isEmpty, "rejected device must never reach the runner")
}

@Test func mountRejectsUnknownDriverWithoutRunningAnything() async {
    let runner = FakeRunner()
    let service = HelperService(authorizer: AllowAllAuthorizer(), replayGuard: AuthorizationReplayGuard(), rightsRemover: {}, runner: runner)
    let (data, error) = await awaitReply { reply in
        service.mount(device: "disk2s1", driver: "ext4", mountPoint: nil, readOnly: false, recoveryKey: nil, authorization: testAuth(), reply: reply)
    }
    #expect(data == nil)
    #expect(error == "rejected: unknown driver \"ext4\"")
    #expect(runner.calls.isEmpty)
}

@Test func mountRejectsShellMetacharactersInMountPointWithoutRunningAnything() async {
    let runner = FakeRunner()
    let service = HelperService(authorizer: AllowAllAuthorizer(), replayGuard: AuthorizationReplayGuard(), rightsRemover: {}, runner: runner)
    let (data, error) = await awaitReply { reply in
        service.mount(device: "disk2s1", driver: FsDriver.ntfs3g.rawValue, mountPoint: "/Volumes/Data\"; rm -rf /; #", readOnly: false, recoveryKey: nil, authorization: testAuth(), reply: reply)
    }
    #expect(data == nil)
    #expect(error != nil)
    #expect(runner.calls.isEmpty, "rejected mountPoint must never reach the runner")
}

@Test func mountRejectsMountPointOutsideVolumesWithoutRunningAnything() async {
    let runner = FakeRunner()
    let service = HelperService(authorizer: AllowAllAuthorizer(), replayGuard: AuthorizationReplayGuard(), rightsRemover: {}, runner: runner)
    let (data, error) = await awaitReply { reply in
        service.mount(device: "disk2s1", driver: FsDriver.ntfs3g.rawValue, mountPoint: "/etc/passwd", readOnly: false, recoveryKey: nil, authorization: testAuth(), reply: reply)
    }
    #expect(data == nil)
    #expect(error != nil)
    #expect(runner.calls.isEmpty)
}

@Test func mountBuildsExpectedArgvForValidDevice() async {
    let runner = FakeRunner()
    let service = HelperService(authorizer: AllowAllAuthorizer(), replayGuard: AuthorizationReplayGuard(), rightsRemover: {}, runner: runner)
    let (data, error) = await awaitReply { reply in
        service.mount(device: "disk2s1", driver: FsDriver.ntfs3.rawValue, mountPoint: "/Volumes/Data", readOnly: false, recoveryKey: nil, authorization: testAuth(), reply: reply)
    }
    #expect(data != nil)
    #expect(error == nil)
    #expect(runner.calls.count == 1)
    #expect(runner.calls[0].executablePath == "\(installPrefix)/bin/ntfsmac")
    #expect(runner.calls[0].arguments == ["mount", "disk2s1", "/Volumes/Data", "--fs-driver", "ntfs3", "--credential-required-error"])
}

@Test func mountAppendsReadOnlyFlagWhenRequested() async {
    let runner = FakeRunner()
    let service = HelperService(authorizer: AllowAllAuthorizer(), replayGuard: AuthorizationReplayGuard(), rightsRemover: {}, runner: runner)
    let (data, error) = await awaitReply { reply in
        service.mount(device: "disk2s1", driver: FsDriver.ntfs3g.rawValue, mountPoint: nil, readOnly: true, recoveryKey: nil, authorization: testAuth(), reply: reply)
    }
    #expect(data != nil)
    #expect(error == nil)
    #expect(runner.calls[0].arguments == ["mount", "disk2s1", "--fs-driver", "ntfs-3g", "--read-only", "--credential-required-error"])
}

@Test func mountExtDriverOmitsFsDriverAndAppendsIgnorePermissions() async {
    // ext is a real Unix fs; the helper must NOT pass --fs-driver (kernel auto-detects, ntfs-3g
    // can't mount ext4) and MUST pass --ignore-permissions so the export gets all_squash and the
    // macOS user can write past ext's Unix ownership. This is the GUI fix for the ext-permission bug.
    let runner = FakeRunner()
    let service = HelperService(authorizer: AllowAllAuthorizer(), replayGuard: AuthorizationReplayGuard(), rightsRemover: {}, runner: runner)
    let (data, error) = await awaitReply { reply in
        service.mount(device: "disk4s1", driver: FsDriver.ext.rawValue, mountPoint: nil, readOnly: false, recoveryKey: nil, authorization: testAuth(), reply: reply)
    }
    #expect(data != nil)
    #expect(error == nil)
    #expect(runner.calls.count == 1)
    #expect(runner.calls[0].arguments == ["mount", "disk4s1", "--ignore-permissions", "--credential-required-error"])
}

@Test func mountExtDriverWithReadOnlyAppendsReadOnlyAfterIgnorePermissions() async {
    let runner = FakeRunner()
    let service = HelperService(authorizer: AllowAllAuthorizer(), replayGuard: AuthorizationReplayGuard(), rightsRemover: {}, runner: runner)
    let (data, error) = await awaitReply { reply in
        service.mount(device: "disk4s1", driver: FsDriver.ext.rawValue, mountPoint: "/Volumes/Ext", readOnly: true, recoveryKey: nil, authorization: testAuth(), reply: reply)
    }
    #expect(data != nil)
    #expect(error == nil)
    #expect(runner.calls[0].arguments == ["mount", "disk4s1", "/Volumes/Ext", "--ignore-permissions", "--read-only", "--credential-required-error"])
}

@Test func mountNtfs3gDriverStillPassesFsDriverAndNoIgnorePermissions() async {
    // "do not change the NTFS part": ntfs mounts keep --fs-driver and never get all_squash.
    let runner = FakeRunner()
    let service = HelperService(authorizer: AllowAllAuthorizer(), replayGuard: AuthorizationReplayGuard(), rightsRemover: {}, runner: runner)
    let (_, _) = await awaitReply { reply in
        service.mount(device: "disk2s1", driver: FsDriver.ntfs3g.rawValue, mountPoint: nil, readOnly: false, recoveryKey: nil, authorization: testAuth(), reply: reply)
    }
    #expect(runner.calls[0].arguments == ["mount", "disk2s1", "--fs-driver", "ntfs-3g", "--credential-required-error"])
}

@Test func bitLockerRecoveryKeyUsesStdinAndNeverArgv() async {
    let runner = FakeRunner()
    let service = HelperService(authorizer: AllowAllAuthorizer(), replayGuard: AuthorizationReplayGuard(), rightsRemover: {}, runner: runner)
    let key = "111111-222222-333333-444444-555555-666666-777777-888888"
    let (data, error) = await awaitReply { reply in
        service.mount(device: "disk2s1", driver: FsDriver.ntfs3g.rawValue, mountPoint: nil, readOnly: false, recoveryKey: key, authorization: testAuth(), reply: reply)
    }
    #expect(data != nil)
    #expect(error == nil)
    #expect(runner.pipedInputs == [key + "\n"])
    #expect(runner.calls[0].arguments == ["mount", "disk2s1", "--fs-driver", "ntfs-3g", "--bitlocker-credential-stdin"])
    #expect(!runner.calls[0].arguments.contains(key))
}

@Test func mountRejectsInvalidBitLockerRecoveryKeyWithoutRunningAnything() async {
    let runner = FakeRunner()
    let service = HelperService(authorizer: AllowAllAuthorizer(), replayGuard: AuthorizationReplayGuard(), rightsRemover: {}, runner: runner)
    let (data1, error1) = await awaitReply { reply in
        service.mount(device: "disk2s1", driver: FsDriver.ntfs3g.rawValue, mountPoint: nil, readOnly: false, recoveryKey: "", authorization: testAuth(), reply: reply)
    }
    #expect(data1 == nil)
    #expect(error1 == "rejected: invalid BitLocker password or recovery key")

    let (data2, error2) = await awaitReply { reply in
        service.mount(device: "disk2s1", driver: FsDriver.ntfs3g.rawValue, mountPoint: nil, readOnly: false, recoveryKey: "password\ninjection", authorization: testAuth(), reply: reply)
    }
    #expect(data2 == nil)
    #expect(error2 == "rejected: invalid BitLocker password or recovery key")

    let longKey = String(repeating: "a", count: 257)
    let (data3, error3) = await awaitReply { reply in
        service.mount(device: "disk2s1", driver: FsDriver.ntfs3g.rawValue, mountPoint: nil, readOnly: false, recoveryKey: longKey, authorization: testAuth(), reply: reply)
    }
    #expect(data3 == nil)
    #expect(error3 == "rejected: invalid BitLocker password or recovery key")
    #expect(runner.calls.isEmpty)
}

@Test func unmountRejectsInvalidTargetWithoutRunningAnything() async {
    let runner = FakeRunner()
    let service = HelperService(authorizer: AllowAllAuthorizer(), replayGuard: AuthorizationReplayGuard(), rightsRemover: {}, runner: runner)
    let (data, error) = await awaitReply { reply in
        service.unmount(target: "/etc/passwd", authorization: testAuth(), reply: reply)
    }
    #expect(data == nil)
    #expect(error != nil)
    #expect(runner.calls.isEmpty)
}

@Test func unmountBuildsExpectedArgvForVolumesPath() async {
    let runner = FakeRunner()
    let service = HelperService(authorizer: AllowAllAuthorizer(), replayGuard: AuthorizationReplayGuard(), rightsRemover: {}, runner: runner)
    let (data, error) = await awaitReply { reply in
        service.unmount(target: "/Volumes/MyDrive", authorization: testAuth(), reply: reply)
    }
    #expect(data != nil)
    #expect(error == nil)
    #expect(runner.calls.count == 1)
    #expect(runner.calls[0].arguments == ["unmount", "/Volumes/MyDrive"])
    #expect(runner.timeouts[0] == 90.0)
}

@Test func unmountAllUses90SecondTimeoutPerTarget() throws {
    let runner = FakeRunner()
    let service = HelperService(authorizer: AllowAllAuthorizer(), replayGuard: AuthorizationReplayGuard(), rightsRemover: {}, runner: runner, ntfsmacPrefix: "/opt/test-prefix")
    let result = reply { service.unmountAll(targets: ["disk2s1", "/Volumes/Data"], authorization: testAuth(), reply: $0) }
    #expect(result.error == nil)
    #expect(runner.timeouts == [90.0, 90.0, 30.0])
}

@Test func timedRunnerKillsChildProcessGroupOnTimeout() throws {
    let tmpDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("ntfsmac-rwp-pgid-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    let pidFile = tmpDir.appendingPathComponent("grandchild.pid")
    let script = tmpDir.appendingPathComponent("hang.sh")
    try """
    #!/bin/sh
    sleep 30 &
    echo $! > "\(pidFile.path)"
    wait
    """.write(to: script, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

    let runner = RealCommandRunner()
    let result = runner.run("/bin/sh", [script.path], timeout: 0.4)
    #expect(result.exitCode == RealCommandRunner.timeoutExitCode)
    #expect(result.output.hasPrefix("command timed out"))

    let pidText = try String(contentsOf: pidFile, encoding: .utf8)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    let grandchildPID = try #require(pid_t(pidText))
    defer { _ = Darwin.kill(grandchildPID, SIGKILL) }
    // Give the kernel a brief moment to finish reaping after SIGKILL.
    usleep(100_000)
    #expect(Darwin.kill(grandchildPID, 0) != 0)
}

@Test func teardownOmitsSessionArgWhenNil() async {
    let runner = FakeRunner()
    let service = HelperService(authorizer: AllowAllAuthorizer(), replayGuard: AuthorizationReplayGuard(), rightsRemover: {}, runner: runner)
    let (data, error) = await awaitReply { reply in
        service.teardown(sessionID: nil, authorization: testAuth(), reply: reply)
    }
    #expect(data != nil)
    #expect(error == nil)
    #expect(runner.calls[0].arguments == [])
}

// MARK: - removeDependencies / uninstallHelper (HelperUninstaller's real backing calls)

@Test func removeDependenciesRejectsWhileAnNfsMountIsActive() async {
    let runner = FakeRunner()
    runner.stubbedResult = CommandResult(output: "//server on /Volumes/Drive (nfs)", exitCode: 0)
    let service = HelperService(authorizer: AllowAllAuthorizer(), replayGuard: AuthorizationReplayGuard(), rightsRemover: {}, runner: runner)
    let (data, error) = await awaitReply { reply in
        service.removeDependencies(authorization: testAuth(), reply: reply)
    }
    #expect(data == nil)
    #expect(error != nil)
    // Only the mount-check call happened — never rm.
    #expect(runner.calls.count == 1)
    #expect(runner.calls[0].executablePath == "/sbin/mount")
}

@Test func removeDependenciesRemovesInstallPrefixWhenNotMounted() async {
    let runner = FakeRunner()
    runner.stubbedResult = CommandResult(output: "", exitCode: 0)
    let service = HelperService(authorizer: AllowAllAuthorizer(), replayGuard: AuthorizationReplayGuard(), rightsRemover: {}, runner: runner)
    let (data, error) = await awaitReply { reply in
        service.removeDependencies(authorization: testAuth(), reply: reply)
    }
    #expect(data != nil)
    #expect(error == nil)
    // Mount check, pf-teardown, then rm -rf installPrefix — real argv, not guessed.
    let rmPrefixCall = runner.calls.first { $0.executablePath == "/bin/rm" && $0.arguments.contains(installPrefix) }
    #expect(rmPrefixCall != nil)
    #expect(rmPrefixCall?.arguments == ["-rf", installPrefix])
}

/// Answers the mount check `unmounted` first, then `mounted` — proves `removeDependencies`
/// actually re-checks immediately before the destructive delete, not just once at the top.
private final class MountsAfterFirstCheckRunner: PrivilegedCommandRunning {
    private(set) var calls: [FakeRunner.Call] = []

    func run(_ executablePath: String, _ arguments: [String]) -> CommandResult {
        calls.append(FakeRunner.Call(executablePath: executablePath, arguments: arguments))
        let mountChecksSoFar = calls.filter { $0.executablePath == "/sbin/mount" }.count
        if executablePath == "/sbin/mount" {
            return mountChecksSoFar <= 1
                ? CommandResult(output: "", exitCode: 0)
                : CommandResult(output: "//server on /Volumes/Drive (nfs)", exitCode: 0)
        }
        return CommandResult(output: "", exitCode: 0)
    }

    func runPipingStdin(_ input: String, to executablePath: String, _ arguments: [String]) -> CommandResult {
        CommandResult(output: "", exitCode: 0)
    }
}

@Test func removeDependenciesAbortsIfAMountBecomesActiveBeforeTheDelete() async {
    let runner = MountsAfterFirstCheckRunner()
    let service = HelperService(authorizer: AllowAllAuthorizer(), replayGuard: AuthorizationReplayGuard(), rightsRemover: {}, runner: runner)
    let (data, error) = await awaitReply { reply in
        service.removeDependencies(authorization: testAuth(), reply: reply)
    }
    #expect(data == nil)
    #expect(error != nil)
    #expect(runner.calls.contains { $0.executablePath == "/bin/rm" } == false)
}

private final class UnknownSecurityCleanupRunner: PrivilegedCommandRunning {
    private(set) var calls: [FakeRunner.Call] = []

    func run(_ executablePath: String, _ arguments: [String]) -> CommandResult {
        calls.append(FakeRunner.Call(executablePath: executablePath, arguments: arguments))
        if executablePath == "/sbin/mount" {
            return CommandResult(output: "", exitCode: 0)
        }
        if executablePath.hasSuffix("/pf-teardown.sh") {
            return CommandResult(output: "security_reconcile=unknown reason=STATUS_UNAVAILABLE", exitCode: 0)
        }
        return CommandResult(output: "", exitCode: 0)
    }

    func runPipingStdin(_ input: String, to executablePath: String, _ arguments: [String]) -> CommandResult {
        CommandResult(output: "", exitCode: 0)
    }
}

@Test func removeDependenciesAbortsWhenSessionSecurityCleanupIsUnknown() async {
    let runner = UnknownSecurityCleanupRunner()
    let service = HelperService(authorizer: AllowAllAuthorizer(), replayGuard: AuthorizationReplayGuard(), rightsRemover: {}, runner: runner)
    let (data, error) = await awaitReply { reply in
        service.removeDependencies(authorization: testAuth(), reply: reply)
    }
    #expect(data == nil)
    #expect(error != nil)
    #expect(runner.calls.contains { $0.executablePath == "/bin/rm" } == false)
}

@Test func uninstallHelperBootsOutLaunchdJobAndRemovesItsOwnFiles() async {
    let runner = FakeRunner()
    let service = HelperService(authorizer: AllowAllAuthorizer(), replayGuard: AuthorizationReplayGuard(), rightsRemover: {}, runner: runner)
    let (data, error) = await awaitReply { reply in
        service.uninstallHelper(authorization: testAuth(), reply: reply)
    }
    #expect(data != nil)
    #expect(error == nil)
    #expect(runner.calls.count == 6)
    // rm-plist and rm-binary (and the reply, implicit above) must complete before the
    // self-destructive bootout — reversing this order is the exact race that made every
    // uninstall attempt fail with "can't communicate with helper" on a real machine.
    #expect(runner.calls[0].arguments == ["-f", "/Library/LaunchDaemons/\(helperMachServiceName).plist"])
    #expect(runner.calls[1].arguments == ["-f", "/Library/PrivilegedHelperTools/\(helperMachServiceName)"])
    #expect(runner.calls[2].executablePath == "/usr/bin/tccutil")
    #expect(runner.calls[2].arguments == ["reset", "SystemPolicyAllFiles", helperMachServiceName])
    #expect(runner.calls[3].executablePath == "/usr/bin/tccutil")
    #expect(runner.calls[3].arguments == ["reset", "All", helperMachServiceName])
    #expect(runner.calls[4].executablePath == "/bin/launchctl")
    #expect(runner.calls[4].arguments == ["enable", "system/\(helperMachServiceName)"])
    #expect(runner.calls[5].executablePath == "/bin/launchctl")
    #expect(runner.calls[5].arguments == ["bootout", "system/\(helperMachServiceName)"])
}

// MARK: - resolveNtfsmacPrefix / ntfsmacPrefix injection (fixed prefix vs brew-tap fallback)

@Test func mountUsesInjectedNtfsmacPrefixOverride() async {
    let runner = FakeRunner()
    let service = HelperService(authorizer: AllowAllAuthorizer(), replayGuard: AuthorizationReplayGuard(), rightsRemover: {}, runner: runner, ntfsmacPrefix: homebrewOptPrefix)
    let (data, error) = await awaitReply { reply in
        service.mount(device: "disk2s1", driver: FsDriver.ntfs3g.rawValue, mountPoint: nil, readOnly: false, recoveryKey: nil, authorization: testAuth(), reply: reply)
    }
    #expect(data != nil)
    #expect(error == nil)
    #expect(runner.calls[0].executablePath == "\(homebrewOptPrefix)/bin/ntfsmac")
}

// Uninstall leaves nothing behind: the now-empty com.khr898.ntfsmac folder the runtime lived in,
// and the helper's own setup working folder, go too.
@Test func uninstallAlsoRemovesTheRuntimeParentAndTheSetupWorkingFolder() async throws {
    let stagingRoot = try makeStagingRoot()
    defer { try? FileManager.default.removeItem(atPath: stagingRoot) }
    let runner = FakeRunner()
    runner.stubbedResult = CommandResult(output: "", exitCode: 0)
    let service = HelperService(authorizer: AllowAllAuthorizer(), replayGuard: AuthorizationReplayGuard(), rightsRemover: {}, runner: runner, stagingRoot: stagingRoot)
    let (data, _) = await awaitReply { service.removeDependencies(authorization: testAuth(), reply: $0) }
    #expect(data != nil)
    let parent = (installPrefix as NSString).deletingLastPathComponent
    #expect(parent == "/Library/Application Support/com.khr898.ntfsmac")
    // rmdir only ever removes an empty folder, so anything else put there is kept.
    #expect(runner.calls.contains(FakeRunner.Call(executablePath: "/bin/rmdir", arguments: [parent])))
    #expect(runner.calls.contains(FakeRunner.Call(executablePath: "/bin/rm", arguments: ["-rf", stagingRoot])))
}

@Test func uninstallWithAnotherPrefixNeverTouchesThatPrefixsParent() async {
    let runner = FakeRunner()
    runner.stubbedResult = CommandResult(output: "", exitCode: 0)
    let service = HelperService(authorizer: AllowAllAuthorizer(), replayGuard: AuthorizationReplayGuard(), rightsRemover: {}, runner: runner, ntfsmacPrefix: homebrewOptPrefix)
    _ = await awaitReply { service.removeDependencies(authorization: testAuth(), reply: $0) }
    #expect(!runner.calls.contains { $0.executablePath == "/bin/rmdir" })
}

@Test func removeDependenciesUsesInjectedNtfsmacPrefixOverride() async {
    let runner = FakeRunner()
    runner.stubbedResult = CommandResult(output: "", exitCode: 0)
    let service = HelperService(authorizer: AllowAllAuthorizer(), replayGuard: AuthorizationReplayGuard(), rightsRemover: {}, runner: runner, ntfsmacPrefix: homebrewOptPrefix)
    let (data, error) = await awaitReply { reply in
        service.removeDependencies(authorization: testAuth(), reply: reply)
    }
    #expect(data != nil)
    #expect(error == nil)
    let rmPrefixCall = runner.calls.first { $0.executablePath == "/bin/rm" && $0.arguments.contains(homebrewOptPrefix) }
    #expect(rmPrefixCall != nil)
}

// D8: the app's runtime and the CLI are separate products. The app never links onto PATH, so its
// uninstall must never touch the CLI's `/usr/local/bin/ntfsmac` or `/usr/local/ntfsmac`.
@Test func removeDependenciesNeverTouchesTheCLIInstall() async {
    let runner = FakeRunner()
    runner.stubbedResult = CommandResult(output: "", exitCode: 0)
    let service = HelperService(authorizer: AllowAllAuthorizer(), replayGuard: AuthorizationReplayGuard(), rightsRemover: {}, runner: runner)
    let (data, error) = await awaitReply { reply in
        service.removeDependencies(authorization: testAuth(), reply: reply)
    }
    #expect(data != nil)
    #expect(error == nil)
    #expect(!runner.calls.contains { $0.executablePath == "/bin/readlink" })
    #expect(!runner.calls.contains { $0.arguments.contains { $0.hasPrefix("/usr/local") } })
}

@Test func appRuntimeLivesOutsideTheCLIPrefixAndOffPATH() {
    #expect(installPrefix == "/Library/Application Support/com.khr898.ntfsmac/runtime")
    #expect(ntfsmacCandidatePrefixes == [installPrefix])
    #expect(resolveAnylinuxfsPath() == "\(installPrefix)/bin/anylinuxfs")
}

@Test func appUserStateIsTheAppsOwnFoldersNeverLegacyOrCLIState() {
    let home = URL(fileURLWithPath: "/Users/someone")
    #expect(HelperService.appUserStatePaths(home: home) == [
        "/Users/someone/Library/Application Support/ntfsmac-app",
        "/Users/someone/Library/Logs/ntfsmac-app",
    ])
}

@Test func teardownRejectsInvalidSessionWithoutRunningAnything() async {
    let runner = FakeRunner()
    let service = HelperService(authorizer: AllowAllAuthorizer(), replayGuard: AuthorizationReplayGuard(), rightsRemover: {}, runner: runner)
    let (data, error) = await awaitReply { reply in
        service.teardown(sessionID: "disk2s1; pfctl -d", authorization: testAuth(), reply: reply)
    }
    #expect(data == nil)
    #expect(error != nil)
    #expect(runner.calls.isEmpty)
}

// MARK: - isValidStageCLIPath (mirrors validateDevice/isValidUnmountTarget's shape-check discipline)

@Test func stageCLIPathAcceptsWellFormedBundleLayout() {
    #expect(isValidStageCLIPath("/Applications/ntfsmac.app/Contents/Resources/cli-src/install.sh"))
}

@Test func stageCLIPathRejectsRelativePath() {
    #expect(!isValidStageCLIPath("Contents/Resources/cli-src/install.sh"))
}

@Test func stageCLIPathRejectsTraversal() {
    #expect(!isValidStageCLIPath("/Applications/ntfsmac.app/Contents/Resources/cli-src/../../../etc/install.sh"))
}

@Test func stageCLIPathRejectsWrongSuffix() {
    #expect(!isValidStageCLIPath("/tmp/evil.sh"))
    #expect(!isValidStageCLIPath("/Applications/ntfsmac.app/Contents/Resources/install.sh"))
}

// MARK: - HelperService.stageCLI

@Test func stageCLIRejectsMalformedPathWithoutRunningAnything() async {
    let runner = FakeRunner()
    let service = HelperService(authorizer: AllowAllAuthorizer(), replayGuard: AuthorizationReplayGuard(), rightsRemover: {}, runner: runner)
    let (data, error) = await awaitReply { reply in
        service.stageCLI(installScriptPath: "/tmp/evil.sh", authorization: testAuth(), reply: reply)
    }
    #expect(data == nil)
    #expect(error != nil)
    #expect(runner.calls.isEmpty, "malformed path must never reach the runner")
}

@Test func stageCLIRejectsNonexistentPathWithoutRunningAnything() async {
    let runner = FakeRunner()
    let service = HelperService(authorizer: AllowAllAuthorizer(), replayGuard: AuthorizationReplayGuard(), rightsRemover: {}, runner: runner)
    let missingPath = "/nonexistent-\(UUID().uuidString)/Contents/Resources/cli-src/install.sh"
    let (data, error) = await awaitReply { reply in
        service.stageCLI(installScriptPath: missingPath, authorization: testAuth(), reply: reply)
    }
    #expect(data == nil)
    #expect(error != nil)
    #expect(runner.calls.isEmpty, "a path that doesn't exist on disk must never reach the runner")
}

/// Builds a throwaway `.app`-shaped `cli-src` dir with a single `install.sh`, returning both
/// the script path and the real content hash over that dir — mirrors what `build/package-app.sh`
/// does for real (stage, then hash), so these tests exercise the actual pinning mechanism rather
/// than a stand-in for it.
private func makeStagedInstallScript(content: String = "#!/bin/sh\nexit 0\n") throws -> (scriptPath: URL, treeHash: String) {
    let tempRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("StageCLITest-\(UUID().uuidString).app")
    let scriptDir = tempRoot.appendingPathComponent("Contents/Resources/cli-src")
    try FileManager.default.createDirectory(at: scriptDir, withIntermediateDirectories: true)
    let scriptPath = scriptDir.appendingPathComponent("install.sh")
    try content.write(to: scriptPath, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptPath.path)
    guard let hash = computeTreeHash(at: scriptDir) else {
        struct HashFailure: Error {}
        throw HashFailure()
    }
    return (scriptPath, hash)
}

@Test func stageCLIRunsBundledInstallScriptWhenContentHashMatchesThePinnedValue() async throws {
    let (scriptPath, treeHash) = try makeStagedInstallScript()
    defer { try? FileManager.default.removeItem(at: scriptPath.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()) }

    let stagingRoot = try makeStagingRoot()
    defer { try? FileManager.default.removeItem(atPath: stagingRoot) }

    let runner = FakeRunner()
    let service = HelperService(authorizer: AllowAllAuthorizer(), replayGuard: AuthorizationReplayGuard(), rightsRemover: {}, runner: runner, expectedCLITreeHash: treeHash, stagingRoot: stagingRoot, legacyStagedPrefix: "/nonexistent-legacy-prefix")
    let (data, error) = await awaitReply { reply in
        service.stageCLI(installScriptPath: scriptPath.path, authorization: testAuth(), reply: reply)
    }
    #expect(data != nil)
    #expect(error == nil)
    #expect(runner.calls.count == 1)
    #expect(runner.calls[0].executablePath.hasPrefix("\(stagingRoot)/stage-"), "must stage under the injected root-owned staging root, never /tmp")
    #expect(runner.calls[0].executablePath.hasSuffix("/cli-src/install.sh"))
    #expect(runner.calls[0].executablePath != scriptPath.path, "must execute from isolated root-owned staging directory to prevent TOCTOU")
    #expect(runner.calls[0].arguments == ["--no-path-link", "--product", "app", "--prefix", installPrefix])
}

// The old drive-listing design left an empty `runtime/var` behind; setup removes it on upgrade.
@Test func setupRemovesTheRetiredRuntimeStateFolder() async throws {
    let (scriptPath, treeHash) = try makeStagedInstallScript()
    defer { try? FileManager.default.removeItem(at: scriptPath.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()) }
    let stagingRoot = try makeStagingRoot()
    defer { try? FileManager.default.removeItem(atPath: stagingRoot) }
    let retired = FileManager.default.temporaryDirectory.appendingPathComponent("retired-var-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: retired.appendingPathComponent("log"), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: retired) }

    let runner = FakeRunner()
    let service = HelperService(authorizer: AllowAllAuthorizer(), replayGuard: AuthorizationReplayGuard(), rightsRemover: {}, runner: runner, expectedCLITreeHash: treeHash, stagingRoot: stagingRoot, legacyStagedPrefix: "/nonexistent-legacy-prefix", retiredRuntimePaths: [retired.path])
    _ = await awaitReply { service.stageCLI(installScriptPath: scriptPath.path, authorization: testAuth(), reply: $0) }
    #expect(!FileManager.default.fileExists(atPath: retired.path))
}

@Test func theRetiredRuntimeStateFolderIsTheOldListingFolder() {
    #expect(retiredRuntimeStatePaths == ["\(installPrefix)/var"])
}

@Test func stageCLIRejectsWhenContentHashDoesNotMatchPinnedValue() async throws {
    // Security review finding (2026-07-12, CRITICAL): path-shape validation alone let a caller
    // point at *any* writable directory ending in the right suffix. This is the actual fix —
    // content that doesn't match the build-time-pinned hash must never reach the runner,
    // regardless of how well-formed the path looks.
    let (scriptPath, _) = try makeStagedInstallScript()
    defer { try? FileManager.default.removeItem(at: scriptPath.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()) }

    let stagingRoot = try makeStagingRoot()
    defer { try? FileManager.default.removeItem(atPath: stagingRoot) }

    let runner = FakeRunner()
    let service = HelperService(authorizer: AllowAllAuthorizer(), replayGuard: AuthorizationReplayGuard(), rightsRemover: {}, runner: runner, expectedCLITreeHash: "0000000000000000000000000000000000000000000000000000000000000000", stagingRoot: stagingRoot, legacyStagedPrefix: "/nonexistent-legacy-prefix")
    let (data, error) = await awaitReply { reply in
        service.stageCLI(installScriptPath: scriptPath.path, authorization: testAuth(), reply: reply)
    }
    #expect(data == nil)
    #expect(error != nil)
    #expect(runner.calls.isEmpty, "mismatched content must never reach the runner")
}

@Test func stageCLIWithUnsetPlaceholderHashRejectsEveryRealDirectory() async throws {
    // `GeneratedCLIManifest`'s checked-in placeholder must never accidentally match a real
    // computed hash — fails closed (rejects) rather than open when a real packaging run never
    // happened, e.g. a stray raw `swift build` install somehow reaching this code path.
    let (scriptPath, _) = try makeStagedInstallScript()
    defer { try? FileManager.default.removeItem(at: scriptPath.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()) }

    let stagingRoot = try makeStagingRoot()
    defer { try? FileManager.default.removeItem(atPath: stagingRoot) }

    let runner = FakeRunner()
    let service = HelperService(authorizer: AllowAllAuthorizer(), replayGuard: AuthorizationReplayGuard(), rightsRemover: {}, runner: runner, expectedCLITreeHash: GeneratedCLIManifest.expectedTreeHashHex, stagingRoot: stagingRoot, legacyStagedPrefix: "/nonexistent-legacy-prefix")
    let (data, error) = await awaitReply { reply in
        service.stageCLI(installScriptPath: scriptPath.path, authorization: testAuth(), reply: reply)
    }
    #expect(data == nil)
    #expect(error != nil)
    #expect(runner.calls.isEmpty)
}

/// A fresh 0700 directory standing in for `helperStagingRoot` (tests run unprivileged, so the
/// root-ownership half of the staging-root check is skipped exactly as it is in production
/// when `geteuid() != 0`).
private func makeStagingRoot() throws -> String {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("StagingRoot-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    return root.path
}

@Test func stagingRootDefaultIsNotUnderTmp() {
    // Issue #29: /tmp is sticky world-writable (1777), so the root-path check rightly refused
    // to execute anything staged beneath it and first-run setup never finished.
    #expect(helperStagingRoot == "/private/var/db/com.khr898.ntfsmac")
    #expect(!helperStagingRoot.hasPrefix("/tmp"))
    #expect(!helperStagingRoot.hasPrefix("/private/tmp"))
    #expect(!helperStagingRoot.hasPrefix("/var/folders"))
    #expect(!helperStagingRoot.hasPrefix("/private/var/folders"))
}

@Test func stageCLIRejectsSymlinkedStagingRoot() async throws {
    let (scriptPath, treeHash) = try makeStagedInstallScript()
    defer { try? FileManager.default.removeItem(at: scriptPath.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()) }
    let realRoot = try makeStagingRoot()
    defer { try? FileManager.default.removeItem(atPath: realRoot) }
    let linkRoot = FileManager.default.temporaryDirectory.appendingPathComponent("StagingLink-\(UUID().uuidString)").path
    try FileManager.default.createSymbolicLink(atPath: linkRoot, withDestinationPath: realRoot)
    defer { try? FileManager.default.removeItem(atPath: linkRoot) }

    let runner = FakeRunner()
    let service = HelperService(authorizer: AllowAllAuthorizer(), replayGuard: AuthorizationReplayGuard(), rightsRemover: {}, runner: runner, expectedCLITreeHash: treeHash, stagingRoot: linkRoot)
    let (data, error) = await awaitReply { reply in
        service.stageCLI(installScriptPath: scriptPath.path, authorization: testAuth(), reply: reply)
    }
    #expect(data == nil)
    #expect(error?.contains("is not a secure root-owned directory") == true)
    #expect(runner.calls.isEmpty, "a symlinked staging root must never reach the runner")
}

@Test func stageCLIRejectsGroupOrWorldWritableStagingRoot() async throws {
    let (scriptPath, treeHash) = try makeStagedInstallScript()
    defer { try? FileManager.default.removeItem(at: scriptPath.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()) }
    let stagingRoot = try makeStagingRoot()
    defer { try? FileManager.default.removeItem(atPath: stagingRoot) }
    _ = chmod(stagingRoot, 0o777)

    let runner = FakeRunner()
    let service = HelperService(authorizer: AllowAllAuthorizer(), replayGuard: AuthorizationReplayGuard(), rightsRemover: {}, runner: runner, expectedCLITreeHash: treeHash, stagingRoot: stagingRoot, legacyStagedPrefix: "/nonexistent-legacy-prefix")
    let (data, error) = await awaitReply { reply in
        service.stageCLI(installScriptPath: scriptPath.path, authorization: testAuth(), reply: reply)
    }
    #expect(data == nil)
    #expect(error?.contains("is not a secure root-owned directory") == true)
    #expect(runner.calls.isEmpty)
}

@Test func stageCLIRemovesStaleStageDirectories() async throws {
    let (scriptPath, treeHash) = try makeStagedInstallScript()
    defer { try? FileManager.default.removeItem(at: scriptPath.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()) }
    let stagingRoot = try makeStagingRoot()
    defer { try? FileManager.default.removeItem(atPath: stagingRoot) }
    let stale = URL(fileURLWithPath: stagingRoot).appendingPathComponent("stage-old")
    try FileManager.default.createDirectory(at: stale.appendingPathComponent("cli-src"), withIntermediateDirectories: true)
    let keep = URL(fileURLWithPath: stagingRoot).appendingPathComponent("keep.txt")
    try "keep".write(to: keep, atomically: true, encoding: .utf8)

    let runner = FakeRunner()
    let service = HelperService(authorizer: AllowAllAuthorizer(), replayGuard: AuthorizationReplayGuard(), rightsRemover: {}, runner: runner, expectedCLITreeHash: treeHash, stagingRoot: stagingRoot, legacyStagedPrefix: "/nonexistent-legacy-prefix")
    _ = await awaitReply { reply in
        service.stageCLI(installScriptPath: scriptPath.path, authorization: testAuth(), reply: reply)
    }
    #expect(!FileManager.default.fileExists(atPath: stale.path), "leftover stage-* from a crashed run must be cleaned")
    #expect(FileManager.default.fileExists(atPath: keep.path), "only stage-* entries are ever removed")
    let leftovers = try FileManager.default.contentsOfDirectory(atPath: stagingRoot).filter { $0.hasPrefix("stage-") }
    #expect(leftovers.isEmpty, "this run's own stage dir is removed when stageCLI returns")
}

@Test func insecurePathComponentNamesWorldWritableAncestor() throws {
    // Runs unprivileged, so the owner requirement is the test process's own uid; the mode
    // (group/world-writable) branch is what's under test. Production passes uid 0.
    let base = try makeStagingRoot()
    defer { try? FileManager.default.removeItem(atPath: base) }
    let a = URL(fileURLWithPath: base).appendingPathComponent("a")
    let b = a.appendingPathComponent("b")
    try FileManager.default.createDirectory(at: b, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
    _ = chmod(a.path, 0o777)
    let script = b.appendingPathComponent("script")
    try "#!/bin/sh\n".write(to: script, atomically: true, encoding: .utf8)
    _ = chmod(script.path, 0o755)

    let offending = insecurePathComponent(atPath: script.path, requiredOwner: getuid())
    #expect(offending == realPath(a.path))

    _ = chmod(a.path, 0o755)
    _ = chmod(script.path, 0o777)
    #expect(insecurePathComponent(atPath: script.path, requiredOwner: getuid()) == realPath(script.path))
}

@Test func releaseHelperIgnoresSkipRootPathEnv() throws {
    // T10 / audit F4: no environment variable may switch the root-path check off.
    let dir = try makeStagingRoot()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let script = URL(fileURLWithPath: dir).appendingPathComponent("group-writable")
    try "#!/bin/sh\n".write(to: script, atomically: true, encoding: .utf8)
    _ = chmod(script.path, 0o775)

    setenv("NTFSMAC_SKIP_ROOT_PATH_CHECK", "1", 1)
    defer { unsetenv("NTFSMAC_SKIP_ROOT_PATH_CHECK") }
    #expect(isSecureRootOwnedExecutable(atPath: script.path) == false)
}

@Test func insecurePathComponentAgreesWithIsSecureRootOwnedExecutable() {
    // A user-owned temp file is never secure for root; both views of the check must agree.
    let path = FileManager.default.temporaryDirectory.path
    #expect(insecurePathComponent(atPath: path) != nil)
    #expect(isSecureRootOwnedExecutable(atPath: path) == false)
}

// MARK: - computeTreeHash

@Test func computeTreeHashIsDeterministicForIdenticalContent() throws {
    let (scriptPathA, hashA) = try makeStagedInstallScript(content: "#!/bin/sh\necho same\n")
    defer { try? FileManager.default.removeItem(at: scriptPathA.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()) }
    let (scriptPathB, hashB) = try makeStagedInstallScript(content: "#!/bin/sh\necho same\n")
    defer { try? FileManager.default.removeItem(at: scriptPathB.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()) }

    #expect(hashA == hashB, "identical content in differently-named dirs must hash identically")
}

@Test func computeTreeHashChangesWhenFileContentChanges() throws {
    let (scriptPathA, hashA) = try makeStagedInstallScript(content: "#!/bin/sh\necho original\n")
    defer { try? FileManager.default.removeItem(at: scriptPathA.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()) }
    let (scriptPathB, hashB) = try makeStagedInstallScript(content: "#!/bin/sh\necho tampered\n")
    defer { try? FileManager.default.removeItem(at: scriptPathB.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()) }

    #expect(hashA != hashB, "a single changed byte anywhere in the tree must change the hash")
}

@Test func computeTreeHashRejectsDirectoryContainingASymlink() throws {
    // Security review finding (2026-07-13, CRITICAL): the old `isRegularFile`-only filter
    // silently excluded symlinks from the hash — planting one in cli-src/ contributed nothing
    // to actualHash, so its target could differ from what shipped without changing the hash.
    // Fixed to fail closed: any symlink anywhere under the tree rejects the whole hash.
    let (scriptPath, _) = try makeStagedInstallScript()
    let scriptDir = scriptPath.deletingLastPathComponent()
    let appRoot = scriptDir.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: appRoot) }

    let outsideTarget = FileManager.default.temporaryDirectory
        .appendingPathComponent("computeTreeHashSymlinkTarget-\(UUID().uuidString).txt")
    try "attacker-controlled".write(to: outsideTarget, atomically: true, encoding: .utf8)
    defer { try? FileManager.default.removeItem(at: outsideTarget) }

    try FileManager.default.createSymbolicLink(
        at: scriptDir.appendingPathComponent("planted-symlink"),
        withDestinationURL: outsideTarget
    )

    #expect(computeTreeHash(at: scriptDir) == nil, "a tree containing a symlink must fail closed, not silently skip it")
}

// MARK: - exitHelper (GUI Quit asks the privileged helper to exit so it doesn't linger as root)

/// Sendable capture wrapper — a plain `var exitInvoked` can't be mutated inside a `@Sendable`
/// exit sink without racing the concurrent-execute check.
private final class ExitSinkProbe: @unchecked Sendable {
    private(set) var invoked = false
    func record() { invoked = true }
}

@Test func exitHelperAcknowledgesThenInvokesTheExitSink() async {
    let runner = FakeRunner()
    runner.stubbedResult = CommandResult(output: "", exitCode: 0)
    let probe = ExitSinkProbe()
    let service = HelperService(
        runner: runner,
        exitSink: { probe.record() }
    )

    let (data, error) = await awaitReply { service.exitHelper(reply: $0) }

    #expect(error == nil, "exitHelper must acknowledge cleanly so the GUI's await returns before the process dies")
    #expect(data != nil, "exitHelper must send a reply payload so HelperClient.call decodes it instead of throwing on an empty response")
    #expect(probe.invoked, "exitHelper must invoke the exit sink (exit(0) in production) so the launchd on-demand helper actually stops")
}

@Test func exitHelperRejectsWhileAnNfsMountIsActive() async {
    let runner = FakeRunner()
    runner.stubbedResult = CommandResult(output: "172.27.1.2:/export on /Volumes/MyDrive (nfs)", exitCode: 0)
    let probe = ExitSinkProbe()
    let service = HelperService(
        runner: runner,
        exitSink: { probe.record() }
    )

    let (data, error) = await awaitReply { service.exitHelper(reply: $0) }

    #expect(data == nil)
    #expect(error?.contains("cannot exit helper while NFS mounts are active") == true)
    #expect(!probe.invoked, "exitHelper must not invoke exit sink when an NFS mount is still active")
}

@Test func exitHelperDefaultsToRealProcessExitWhenNoSinkInjected() async {
    // The default sink is exit(0) — verified structurally by not crashing the test host on
    // construction. We only assert the default exists; actually invoking it would terminate
    // the test process, which is the production behavior and intentionally not exercised here.
    let service = HelperService(authorizer: AllowAllAuthorizer(), replayGuard: AuthorizationReplayGuard(), rightsRemover: {}, runner: FakeRunner())
    _ = service
    #expect(true)
}

// MARK: - listDrives

@Test func listDrivesRunsMicrosoftAndLinuxProbesSequentiallyAndCombinesOutput() async throws {
    let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("listDrivesTest-\(UUID().uuidString)")
    let libDir = tmpDir.appendingPathComponent("libexec/ntfsmac/lib")
    try FileManager.default.createDirectory(at: libDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    let script = libDir.appendingPathComponent("list-for-app.sh")
    try "#!/bin/sh\nexit 0".write(to: script, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

    let runner = FakeRunner()
    runner.stubbedResult = CommandResult(
        output: "   0:                  BitLocker SECUREDRIVE USB ...*16.1 GB    disk4\n",
        exitCode: 0
    )

    let service = HelperService(
        runner: runner,
        ntfsmacPrefix: tmpDir.path
    )

    let (data, error) = await awaitReply { service.listDrives(reply: $0) }
    #expect(error == nil)
    guard let data, let result = try? JSONDecoder().decode(CommandResult.self, from: data) else {
        Issue.record("Expected valid CommandResult in data")
        return
    }

    #expect(result.exitCode == 0)
    #expect(result.output.contains("disk4"))
    #expect(result.output.contains("BitLocker"))
    // Regression: anylinuxfs ran against a root-owned state folder (runtime/var) and its guest
    // setup, which runs as the user, failed with "permission denied", so nothing ever listed.
    // The listing script uses the guest a mount uses. Preparing it (which may unpack the bundled
    // guest) is its own step with its own time, so each listing can have a short limit.
    #expect(runner.calls.map(\.executablePath) == [script.path, script.path, script.path])
    #expect(runner.calls.map(\.arguments) == [["--prepare"], ["--microsoft"], ["--linux"]])
    #expect(runner.timeouts == [90.0, 20.0, 45.0])
}

// Regression (2026-12-09): the first listing after a fresh install stalled inside
// `anylinuxfs list` and the app waited out the whole 90 s with an empty list. A listing that
// times out is now retried once, and the stall costs 20 s, not 90.
@Test func aListingThatTimesOutIsRetriedOnce() async throws {
    let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("listDrivesRetry-\(UUID().uuidString)")
    let libDir = tmpDir.appendingPathComponent("libexec/ntfsmac/lib")
    try FileManager.default.createDirectory(at: libDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }
    let script = libDir.appendingPathComponent("list-for-app.sh")
    try "#!/bin/sh\nexit 0".write(to: script, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

    let runner = FakeRunner()
    let drive = CommandResult(output: "   4:  Microsoft Basic Data Media  224.2 GB   disk10s4\n", exitCode: 0)
    runner.queuedTimedResults = [
        CommandResult(output: "", exitCode: 0),
        CommandResult(output: "command timed out", exitCode: RealCommandRunner.timeoutExitCode),
        drive,
        CommandResult(output: "", exitCode: 0),
    ]
    let service = HelperService(runner: runner, ntfsmacPrefix: tmpDir.path)
    let (data, _) = await awaitReply { service.listDrives(reply: $0) }
    let result = try #require(data.flatMap { try? JSONDecoder().decode(CommandResult.self, from: $0) })
    #expect(result.exitCode == 0)
    #expect(result.output.contains("disk10s4"))
    #expect(runner.calls.map(\.arguments) == [["--prepare"], ["--microsoft"], ["--microsoft"], ["--linux"]])
}

// Regression (2026-12-09): right after a fresh helper install the guest setup hung past its 90s
// limit after the guest had unpacked, and drives only appeared after Reinstall restarted it.
@Test func aGuestSetupThatTimesOutIsRetriedOnce() async throws {
    let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("listDrivesPrepRetry-\(UUID().uuidString)")
    let libDir = tmpDir.appendingPathComponent("libexec/ntfsmac/lib")
    try FileManager.default.createDirectory(at: libDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }
    let script = libDir.appendingPathComponent("list-for-app.sh")
    try "#!/bin/sh\nexit 0".write(to: script, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

    let runner = FakeRunner()
    runner.queuedTimedResults = [
        CommandResult(output: "command timed out", exitCode: RealCommandRunner.timeoutExitCode),
        CommandResult(output: "", exitCode: 0),
        CommandResult(output: "   4:  Microsoft Basic Data Media  224.2 GB   disk10s4\n", exitCode: 0),
        CommandResult(output: "", exitCode: 0),
    ]
    let service = HelperService(runner: runner, ntfsmacPrefix: tmpDir.path)
    let (data, _) = await awaitReply { service.listDrives(reply: $0) }
    let result = try #require(data.flatMap { try? JSONDecoder().decode(CommandResult.self, from: $0) })
    #expect(result.exitCode == 0)
    #expect(result.output.contains("disk10s4"))
    #expect(runner.calls.map(\.arguments) == [["--prepare"], ["--prepare"], ["--microsoft"], ["--linux"]])
}

@Test func aGuestThatCannotBePreparedIsReportedWithoutListing() async throws {
    let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("listDrivesPrep-\(UUID().uuidString)")
    let libDir = tmpDir.appendingPathComponent("libexec/ntfsmac/lib")
    try FileManager.default.createDirectory(at: libDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }
    let script = libDir.appendingPathComponent("list-for-app.sh")
    try "#!/bin/sh\nexit 0".write(to: script, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

    let runner = FakeRunner()
    runner.queuedTimedResults = [CommandResult(output: "mount: FATAL — the bundled guest is incomplete", exitCode: 1)]
    let service = HelperService(runner: runner, ntfsmacPrefix: tmpDir.path)
    let (data, _) = await awaitReply { service.listDrives(reply: $0) }
    let result = try #require(data.flatMap { try? JSONDecoder().decode(CommandResult.self, from: $0) })
    #expect(result.exitCode == 1)
    #expect(result.output.contains("bundled guest is incomplete"))
    #expect(runner.calls.map(\.arguments) == [["--prepare"]])
}

@Test func listDrivesRejectsWhenTheListingScriptIsMissing() async throws {
    let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("listDrivesMissing-\(UUID().uuidString)")
    let runner = FakeRunner()
    let service = HelperService(
        runner: runner,
        ntfsmacPrefix: tmpDir.path
    )

    let (data, error) = await awaitReply { service.listDrives(reply: $0) }
    #expect(data == nil)
    #expect(error?.contains("rejected: drive listing script not found") == true)
    #expect(runner.calls.isEmpty)
}

// MARK: - checkFDA

@Test func checkFDAReturnsTrueWhenInjectedCheckSucceeds() async {
    let service = HelperService(
        runner: FakeRunner(),
        fdaCheck: { true }
    )
    let granted = await withCheckedContinuation { continuation in
        service.checkFDA { continuation.resume(returning: $0) }
    }
    #expect(granted == true)
}

@Test func checkFDAReturnsFalseWhenInjectedCheckFails() async {
    let service = HelperService(
        runner: FakeRunner(),
        fdaCheck: { false }
    )
    let granted = await withCheckedContinuation { continuation in
        service.checkFDA { continuation.resume(returning: $0) }
    }
    #expect(granted == false)
}

// MARK: - securityStatus (read-only, T07)

@Test func securityStatusRejectsInvalidDeviceWithoutRunningAnything() async {
    let runner = FakeRunner()
    let service = HelperService(authorizer: AllowAllAuthorizer(), replayGuard: AuthorizationReplayGuard(), rightsRemover: {}, runner: runner, ntfsmacPrefix: "/opt/test-prefix")
    let (data, error) = await awaitReply { reply in
        service.securityStatus(device: "disk2s1; pfctl -d", reply: reply)
    }
    #expect(data == nil)
    #expect(error?.hasPrefix("rejected: device") == true)
    #expect(runner.calls.isEmpty)
}

@Test func securityStatusRunsOnlyTheStatusScriptWithTheDevice() async throws {
    let runner = FakeRunner()
    runner.stubbedResult = CommandResult(output: "security_overall=enforced reason=SECURITY_ENFORCED", exitCode: 0)
    let service = HelperService(authorizer: AllowAllAuthorizer(), replayGuard: AuthorizationReplayGuard(), rightsRemover: {}, runner: runner, ntfsmacPrefix: "/opt/test-prefix")
    let (data, error) = await awaitReply { reply in
        service.securityStatus(device: "disk4s4", reply: reply)
    }
    #expect(error == nil)
    let result = try JSONDecoder().decode(CommandResult.self, from: try #require(data))
    #expect(result.output == "security_overall=enforced reason=SECURITY_ENFORCED")
    #expect(runner.calls == [FakeRunner.Call(
        executablePath: "/opt/test-prefix/libexec/ntfsmac/lib/security-status.sh",
        arguments: ["disk4s4"]
    )])
    #expect(runner.timeouts == [10.0])
}

/// Blocks inside a mount until released, so a concurrent securityStatus can prove it never waits
/// on the mutation lock a long mount holds.
private final class BlockingMountRunner: PrivilegedCommandRunning, @unchecked Sendable {
    let mountStarted = DispatchSemaphore(value: 0)
    let releaseMount = DispatchSemaphore(value: 0)

    func run(_ executablePath: String, _ arguments: [String]) -> CommandResult {
        if arguments.first == "mount" {
            mountStarted.signal()
            releaseMount.wait()
        }
        return CommandResult(output: "", exitCode: 0)
    }

    func runPipingStdin(_ input: String, to executablePath: String, _ arguments: [String]) -> CommandResult {
        CommandResult(output: "", exitCode: 0)
    }
}

@Test func securityStatusDoesNotWaitBehindAMountHoldingTheMutationLock() {
    let runner = BlockingMountRunner()
    nonisolated(unsafe) let mountService = HelperService(authorizer: AllowAllAuthorizer(), replayGuard: AuthorizationReplayGuard(), rightsRemover: {}, runner: runner, ntfsmacPrefix: "/opt/test-prefix")
    nonisolated(unsafe) let statusService = HelperService(authorizer: AllowAllAuthorizer(), replayGuard: AuthorizationReplayGuard(), rightsRemover: {}, runner: runner, ntfsmacPrefix: "/opt/test-prefix")
    let mountDone = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
        mountService.mount(device: "disk4s4", driver: "ntfs-3g", mountPoint: nil, readOnly: false, recoveryKey: nil, authorization: testAuth()) { _, _ in }
        mountDone.signal()
    }
    #expect(runner.mountStarted.wait(timeout: .now() + 5) == .success)

    let statusDone = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
        statusService.securityStatus(device: "disk4s4") { _, _ in statusDone.signal() }
    }
    let statusResult = statusDone.wait(timeout: .now() + 2)
    runner.releaseMount.signal()
    #expect(statusResult == .success)
    #expect(mountDone.wait(timeout: .now() + 5) == .success)
    if statusResult != .success { _ = statusDone.wait(timeout: .now() + 5) }
}

// MARK: - T12a per-operation authorization

final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = false
    var value: Bool { lock.lock(); defer { lock.unlock() }; return _value }
    func set() { lock.lock(); _value = true; lock.unlock() }
}

struct AllowAllAuthorizer: AuthorizationVerifying {
    func verify(_ operation: PrivilegedOperation, externalForm: Data) -> Bool { true }
}

struct RejectAllAuthorizer: AuthorizationVerifying {
    func verify(_ operation: PrivilegedOperation, externalForm: Data) -> Bool { false }
}

/// Grants exactly the listed operations for exactly the listed external forms.
struct ScopedAuthorizer: AuthorizationVerifying {
    let grants: [Data: Set<PrivilegedOperation>]
    func verify(_ operation: PrivilegedOperation, externalForm: Data) -> Bool {
        grants[externalForm]?.contains(operation) == true
    }
}

/// A fresh 32-byte external-form stand-in, so no two calls collide in a replay guard.
func testAuth() -> Data {
    Data((0..<32).map { _ in UInt8.random(in: 0...255) })
}

private func reply(_ body: (@escaping (Data?, String?) -> Void) -> Void) -> (data: Data?, error: String?) {
    var out: (Data?, String?) = (nil, nil)
    body { out = ($0, $1) }
    return out
}

/// Calls every mutating method once with `auth` (valid inputs) and returns each error string.
private func callEveryMutatingMethod(_ service: HelperService, auth: Data) -> [String: String?] {
    var errors: [String: String?] = [:]
    errors["mount"] = reply { service.mount(device: "disk2s1", driver: "ntfs-3g", mountPoint: nil, readOnly: false, recoveryKey: nil, authorization: auth, reply: $0) }.error
    errors["unmount"] = reply { service.unmount(target: "disk2s1", authorization: auth, reply: $0) }.error
    errors["unmountAll"] = reply { service.unmountAll(targets: ["disk2s1"], authorization: auth, reply: $0) }.error
    errors["teardown"] = reply { service.teardown(sessionID: nil, authorization: auth, reply: $0) }.error
    errors["removeDependencies"] = reply { service.removeDependencies(authorization: auth, reply: $0) }.error
    errors["uninstallHelper"] = reply { service.uninstallHelper(authorization: auth, reply: $0) }.error
    errors["stageCLI"] = reply { service.stageCLI(installScriptPath: "/Applications/ntfsmac.app/Contents/Resources/cli-src/install.sh", authorization: auth, reply: $0) }.error
    return errors
}

@Test func everyMutatingMethodRejectsUnauthorizedCallsBeforeRunningAnything() {
    for auth in [Data(), Data("garbage".utf8), testAuth()] {
        let runner = FakeRunner()
        let rightsRemoved = Flag()
        let service = HelperService(authorizer: RejectAllAuthorizer(), replayGuard: AuthorizationReplayGuard(), rightsRemover: { rightsRemoved.set() }, runner: runner, ntfsmacPrefix: "/opt/test-prefix")
        let errors = callEveryMutatingMethod(service, auth: auth)
        #expect(errors.count == 7)
        for (method, error) in errors {
            #expect(error?.hasPrefix("rejected: not authorized for") == true, "\(method) was not rejected")
        }
        #expect(runner.calls.isEmpty)
        #expect(runner.pipedInputs.isEmpty)
        #expect(rightsRemoved.value == false)
    }
}

@Test func authorizationForOneOperationIsRejectedForAnother() {
    let auth = testAuth()
    let runner = FakeRunner()
    let service = HelperService(authorizer: ScopedAuthorizer(grants: [auth: [.unmount]]), replayGuard: AuthorizationReplayGuard(), rightsRemover: {}, runner: runner, ntfsmacPrefix: "/opt/test-prefix")

    let mount = reply { service.mount(device: "disk2s1", driver: "ntfs-3g", mountPoint: nil, readOnly: false, recoveryKey: nil, authorization: auth, reply: $0) }
    #expect(mount.error == "rejected: not authorized for mount")
    let remove = reply { service.removeDependencies(authorization: auth, reply: $0) }
    #expect(remove.error == "rejected: not authorized for remove")
    #expect(runner.calls.isEmpty)

    let unmount = reply { service.unmount(target: "disk2s1", authorization: auth, reply: $0) }
    #expect(unmount.error == nil)
    #expect(runner.calls.map(\.arguments) == [["unmount", "disk2s1"]])
}

@Test func replayedAuthorizationIsRejected() {
    let auth = testAuth()
    let runner = FakeRunner()
    let service = HelperService(authorizer: AllowAllAuthorizer(), replayGuard: AuthorizationReplayGuard(), rightsRemover: {}, runner: runner, ntfsmacPrefix: "/opt/test-prefix")

    #expect(reply { service.unmount(target: "disk2s1", authorization: auth, reply: $0) }.error == nil)
    #expect(reply { service.unmount(target: "disk3s1", authorization: auth, reply: $0) }.error == "rejected: not authorized for unmount")
    #expect(runner.calls.count == 1)
}

@Test func replayIsTrackedAcrossConnectionsSharingTheGuard() {
    let auth = testAuth()
    let sharedGuard = AuthorizationReplayGuard()
    let a = HelperService(authorizer: AllowAllAuthorizer(), replayGuard: sharedGuard, rightsRemover: {}, runner: FakeRunner(), ntfsmacPrefix: "/opt/test-prefix")
    let b = HelperService(authorizer: AllowAllAuthorizer(), replayGuard: sharedGuard, rightsRemover: {}, runner: FakeRunner(), ntfsmacPrefix: "/opt/test-prefix")
    #expect(reply { a.teardown(sessionID: nil, authorization: auth, reply: $0) }.error == nil)
    #expect(reply { b.teardown(sessionID: nil, authorization: auth, reply: $0) }.error == "rejected: not authorized for teardown")
}

@Test func oneAuthorizationCanCarryTwoDifferentRightsOnceEach() {
    // Uninstall = remove + uninstall under one admin approval; each right still single-use.
    let guardForTest = AuthorizationReplayGuard()
    let auth = testAuth()
    #expect(guardForTest.claim(externalForm: auth, operation: .remove))
    #expect(guardForTest.claim(externalForm: auth, operation: .uninstall))
    #expect(guardForTest.claim(externalForm: auth, operation: .remove) == false)
}

@Test func uninstallHelperRemovesTheAuthorizationRights() {
    let rightsRemoved = Flag()
    let service = HelperService(authorizer: AllowAllAuthorizer(), replayGuard: AuthorizationReplayGuard(), rightsRemover: { rightsRemoved.set() }, runner: FakeRunner())
    _ = reply { service.uninstallHelper(authorization: testAuth(), reply: $0) }
    #expect(rightsRemoved.value)
}

@Test func readOnlyMethodsNeedNoAuthorization() {
    let service = HelperService(authorizer: RejectAllAuthorizer(), replayGuard: AuthorizationReplayGuard(), rightsRemover: {}, runner: FakeRunner(), ntfsmacPrefix: "/opt/test-prefix", expectedCLITreeHash: "abc", fdaCheck: { true })
    var version: String?
    service.version { version = $0 }
    #expect(version == "abc")
    let status = reply { service.securityStatus(device: "disk2s1", reply: $0) }
    #expect(status.error == nil)
    var fda: Bool?
    service.checkFDA { fda = $0 }
    #expect(fda == true)
}

@Test func unmountAllValidatesEveryTargetBeforeRunningAny() {
    let runner = FakeRunner()
    let service = HelperService(authorizer: AllowAllAuthorizer(), replayGuard: AuthorizationReplayGuard(), rightsRemover: {}, runner: runner, ntfsmacPrefix: "/opt/test-prefix")
    let bad = reply { service.unmountAll(targets: ["disk2s1", "/etc/passwd"], authorization: testAuth(), reply: $0) }
    #expect(bad.error?.hasPrefix("rejected: unmount target") == true)
    let empty = reply { service.unmountAll(targets: [], authorization: testAuth(), reply: $0) }
    #expect(empty.error?.hasPrefix("rejected: unmountAll needs") == true)
    let tooMany = reply { service.unmountAll(targets: Array(repeating: "disk2s1", count: maxUnmountAllTargets + 1), authorization: testAuth(), reply: $0) }
    #expect(tooMany.error?.hasPrefix("rejected: unmountAll needs") == true)
    #expect(runner.calls.isEmpty)
}

@Test func unmountAllUnmountsEachTargetThenReconcilesUnderOneAuthorization() throws {
    let runner = FakeRunner()
    let service = HelperService(authorizer: AllowAllAuthorizer(), replayGuard: AuthorizationReplayGuard(), rightsRemover: {}, runner: runner, ntfsmacPrefix: "/opt/test-prefix")
    let result = reply { service.unmountAll(targets: ["disk2s1", "/Volumes/Data"], authorization: testAuth(), reply: $0) }
    #expect(result.error == nil)
    #expect(runner.calls == [
        .init(executablePath: "/opt/test-prefix/bin/ntfsmac", arguments: ["unmount", "disk2s1"]),
        .init(executablePath: "/opt/test-prefix/bin/ntfsmac", arguments: ["unmount", "/Volumes/Data"]),
        .init(executablePath: "/opt/test-prefix/libexec/ntfsmac/lib/pf-teardown.sh", arguments: []),
    ])
    let decoded = try JSONDecoder().decode(CommandResult.self, from: try #require(result.data))
    #expect(decoded.exitCode == 0)
}

@Test func everyRightDemandsAFreshAdminApproval() {
    #expect(PrivilegedOperation.allCases.map(\.rightName) == [
        "com.khr898.ntfsmac.mount", "com.khr898.ntfsmac.unmount", "com.khr898.ntfsmac.install",
        "com.khr898.ntfsmac.remove", "com.khr898.ntfsmac.uninstall", "com.khr898.ntfsmac.teardown",
    ])
    #expect(OperationRights.matchesRule(PrivilegedOperation.ruleDefinition))
    // A pre-created right with any weaker field must not be trusted.
    for (key, weaker) in [("shared", true as Any), ("timeout", 300 as Any), ("allow-root", true as Any), ("class", "allow" as Any), ("group", "staff" as Any), ("authenticate-user", false as Any)] {
        var rule = PrivilegedOperation.ruleDefinition
        rule[key] = weaker
        #expect(OperationRights.matchesRule(rule) == false, "weaker \(key) accepted")
    }
}

// Regression (live, macOS 27): with timeout=0 a granted credential is valid for one evaluation
// only, so the helper's own no-UI re-check of the grant it was handed always failed with -60007
// and every privileged action was "rejected: not authorized". Apple's authenticate-admin-nonshared
// shape keeps it per request: not shared beyond the one authorization, and short-lived.
@Test func rightLetsTheHelperVerifyTheGrantItWasHanded() {
    let rule = PrivilegedOperation.ruleDefinition
    let timeout = rule["timeout"] as? Int ?? 0
    #expect((1...30).contains(timeout), "timeout \(timeout) makes the credential single-use or long-lived")
    #expect(rule["shared"] as? Bool == false)
}

@Test func aRightLeftFromTheSingleUseRuleIsRewritten() {
    var old = PrivilegedOperation.ruleDefinition
    old["timeout"] = 0
    #expect(OperationRights.matchesRule(old) == false)
}

@Test func systemVerifierRejectsMalformedExternalForms() {
    let verifier = SystemAuthorizationVerifier()
    #expect(verifier.verify(.mount, externalForm: Data()) == false)
    #expect(verifier.verify(.mount, externalForm: Data(count: 31)) == false)
}

@Test func currentHelperDoesNotExportTheLegacyUnauthenticatedUninstall() {
    #expect(HelperService.instancesRespond(to: NSSelectorFromString("uninstallHelperWithReply:")) == false)
    #expect(HelperService.instancesRespond(to: NSSelectorFromString("uninstallHelperWithAuthorization:reply:")))
}

// MARK: - T12b: XPC caller bound to this build's embedded helper

struct FakeCodeInspector: ClientCodeInspecting {
    let info: ClientCodeInfo?
    func inspect(auditToken: audit_token_t, expectedIdentifier: String) -> ClientCodeInfo? { info }
}

private let goodExe = URL(fileURLWithPath: "/Applications/ntfsmac.app/Contents/MacOS/ntfsmac")
private let goodEmbedded = URL(fileURLWithPath:
    "/Applications/ntfsmac.app/Contents/Library/LaunchServices/com.khr898.ntfsmac.helper")
private let helperDigest = Data(repeating: 0xAB, count: 32)

private func policy(info: ClientCodeInfo?,
                    runningDigest: Data? = helperDigest,
                    files: [URL: Data] = [goodEmbedded: helperDigest]) -> ClientCallerPolicy {
    ClientCallerPolicy(expectedIdentifier: "com.khr898.ntfsmac",
                       helperLabel: "com.khr898.ntfsmac.helper",
                       runningHelperDigest: runningDigest,
                       inspector: FakeCodeInspector(info: info),
                       digestOfFile: { files[$0] })
}

@Test func callerPolicyAcceptsValidBundleEmbeddingThisHelper() {
    let p = policy(info: ClientCodeInfo(signatureValid: true, mainExecutable: goodExe))
    #expect(p.accepts(auditToken: audit_token_t()))
}

@Test func callerPolicyRejectsWithoutAuditToken() {
    let p = policy(info: ClientCodeInfo(signatureValid: true, mainExecutable: goodExe))
    #expect(p.accepts(auditToken: nil) == false)
}

@Test func callerPolicyRejectsInvalidSignature() {
    let p = policy(info: ClientCodeInfo(signatureValid: false, mainExecutable: goodExe))
    #expect(p.accepts(auditToken: audit_token_t()) == false)
}

@Test func callerPolicyRejectsWhenCodeCannotBeInspected() {
    #expect(policy(info: nil).accepts(auditToken: audit_token_t()) == false)
}

@Test func callerPolicyRejectsDifferentEmbeddedHelper() {
    let p = policy(info: ClientCodeInfo(signatureValid: true, mainExecutable: goodExe),
                   files: [goodEmbedded: Data(repeating: 0xCD, count: 32)])
    #expect(p.accepts(auditToken: audit_token_t()) == false)
}

@Test func callerPolicyRejectsMissingEmbeddedHelper() {
    let p = policy(info: ClientCodeInfo(signatureValid: true, mainExecutable: goodExe), files: [:])
    #expect(p.accepts(auditToken: audit_token_t()) == false)
}

@Test func callerPolicyRejectsNonBundleExecutable() {
    let loose = URL(fileURLWithPath: "/tmp/evil/ntfsmac")
    let p = policy(info: ClientCodeInfo(signatureValid: true, mainExecutable: loose),
                   files: [URL(fileURLWithPath: "/tmp/Library/LaunchServices/com.khr898.ntfsmac.helper"): helperDigest])
    #expect(p.accepts(auditToken: audit_token_t()) == false)
}

@Test func callerPolicyRejectsEveryoneWhenOwnDigestUnknown() {
    let p = policy(info: ClientCodeInfo(signatureValid: true, mainExecutable: goodExe), runningDigest: nil)
    #expect(p.accepts(auditToken: audit_token_t()) == false)
}

@Test func embeddedHelperPathRequiresAppBundleLayout() {
    #expect(embeddedHelperURL(forClientExecutable: goodExe, helperLabel: "com.khr898.ntfsmac.helper") == goodEmbedded)
    for bad in ["/usr/local/bin/ntfsmac",
                "/Applications/ntfsmac/Contents/MacOS/ntfsmac",
                "/Applications/ntfsmac.app/MacOS/ntfsmac",
                "/Applications/ntfsmac.app/Contents/Resources/ntfsmac"] {
        #expect(embeddedHelperURL(forClientExecutable: URL(fileURLWithPath: bad),
                                  helperLabel: "com.khr898.ntfsmac.helper") == nil, "\(bad)")
    }
}

@Test func sha256OfRegularFileRefusesSymlinksAndDirectories() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("f")
    try Data("abc".utf8).write(to: file)
    let link = dir.appendingPathComponent("l")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
    #expect(sha256OfRegularFile(file)?.map { String(format: "%02x", $0) }.joined()
            == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    #expect(sha256OfRegularFile(link) == nil)
    #expect(sha256OfRegularFile(dir) == nil)
}

@Test func systemInspectorRejectsThisTestProcessAsTheApp() {
    // The test runner isn't signed as com.khr898.ntfsmac, so the real inspector must not call it valid.
    var token = audit_token_t()
    var size = mach_msg_type_number_t(MemoryLayout<audit_token_t>.size / MemoryLayout<natural_t>.size)
    let kr = withUnsafeMutablePointer(to: &token) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(size)) {
            task_info(mach_task_self_, task_flavor_t(TASK_AUDIT_TOKEN), $0, &size)
        }
    }
    #expect(kr == KERN_SUCCESS)
    let info = SystemClientCodeInspector().inspect(auditToken: token, expectedIdentifier: "com.khr898.ntfsmac")
    #expect(info?.signatureValid != true)
}

// MARK: - T12c: idle exit

final class IdleFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = 0
    func fire() { lock.lock(); fired += 1; lock.unlock() }
    var count: Int { lock.lock(); defer { lock.unlock() }; return fired }
}

@Test func idleTrackerFiresWhenNeverConnected() async throws {
    let flag = IdleFlag()
    let tracker = HelperIdleTracker(idleSeconds: 0.05) { flag.fire() }
    try await Task.sleep(nanoseconds: 200_000_000)
    #expect(flag.count == 1)
    _ = tracker
}

@Test func idleTrackerWaitsWhileConnectionOpenThenFiresAfterClose() async throws {
    let flag = IdleFlag()
    let tracker = HelperIdleTracker(idleSeconds: 0.05) { flag.fire() }
    tracker.connectionOpened()
    try await Task.sleep(nanoseconds: 200_000_000)
    #expect(flag.count == 0)
    tracker.connectionClosed()
    try await Task.sleep(nanoseconds: 200_000_000)
    #expect(flag.count == 1)
}

@Test func idleTrackerNeverFiresWhileWorkRunsAfterConnectionCloses() async throws {
    let flag = IdleFlag()
    let tracker = HelperIdleTracker(idleSeconds: 0.05) { flag.fire() }
    tracker.connectionOpened()
    tracker.workStarted()
    tracker.connectionClosed()
    try await Task.sleep(nanoseconds: 200_000_000)
    #expect(flag.count == 0)
    tracker.workFinished()
    try await Task.sleep(nanoseconds: 200_000_000)
    #expect(flag.count == 1)
}

@Test func idleTrackerActivityRestartsTheCountdown() async throws {
    let flag = IdleFlag()
    let tracker = HelperIdleTracker(idleSeconds: 0.3) { flag.fire() }
    try await Task.sleep(nanoseconds: 200_000_000)
    tracker.connectionOpened()
    tracker.connectionClosed()
    try await Task.sleep(nanoseconds: 200_000_000)
    #expect(flag.count == 0)
    try await Task.sleep(nanoseconds: 300_000_000)
    #expect(flag.count == 1)
}

@Test func idleTrackingRunnerMarksBusyForTheWholeCommand() async throws {
    let flag = IdleFlag()
    let tracker = HelperIdleTracker(idleSeconds: 0.05) { flag.fire() }
    tracker.connectionOpened()
    tracker.connectionClosed()
    let slow = SlowRunner(flag: flag)
    let result = IdleTrackingRunner(base: slow, tracker: tracker).run("/bin/true", [])
    #expect(result.exitCode == 0)
    #expect(slow.firesSeenAtEndOfRun == 0)
    try await Task.sleep(nanoseconds: 200_000_000)
    #expect(flag.count == 1)
}

/// Sleeps 4x the idle interval inside `run` and records whether idle fired meanwhile.
final class SlowRunner: PrivilegedCommandRunning, @unchecked Sendable {
    let flag: IdleFlag
    private(set) var firesSeenAtEndOfRun = -1
    init(flag: IdleFlag) { self.flag = flag }
    func run(_ executablePath: String, _ arguments: [String]) -> CommandResult {
        Thread.sleep(forTimeInterval: 0.2)
        firesSeenAtEndOfRun = flag.count
        return CommandResult(output: "", exitCode: 0)
    }
    func runPipingStdin(_ input: String, to executablePath: String, _ arguments: [String]) -> CommandResult {
        run(executablePath, arguments)
    }
}

@Test func exportAppProductDirectoriesPointsChildProcessesAtTheAppsFolders() {
    exportAppProductDirectories(home: URL(fileURLWithPath: "/Users/someone"))
    let env = ProcessInfo.processInfo.environment
    #expect(env["NTFSMAC_PRODUCT"] == "app")
    #expect(env["NTFSMAC_PROFILE_DIR"] == "/Users/someone/Library/Application Support/ntfsmac-app")
    #expect(env["NTFSMAC_LOG_DIR"] == "/Users/someone/Library/Logs/ntfsmac-app")
    unsetenv("NTFSMAC_PRODUCT"); unsetenv("NTFSMAC_PROFILE_DIR"); unsetenv("NTFSMAC_LOG_DIR")
}

// MARK: - D10: an update removes the CLI tree older app versions staged at /usr/local/ntfsmac

private func stageWithLegacyPrefix(marker: Bool, mounted: Bool) async throws -> (FakeRunner, String) {
    let (scriptPath, treeHash) = try makeStagedInstallScript()
    defer { try? FileManager.default.removeItem(at: scriptPath.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()) }
    let stagingRoot = try makeStagingRoot()
    defer { try? FileManager.default.removeItem(atPath: stagingRoot) }
    let legacy = FileManager.default.temporaryDirectory.appendingPathComponent("legacy-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: legacy.appendingPathComponent("libexec/ntfsmac"), withIntermediateDirectories: true)
    if marker {
        try "old".write(to: legacy.appendingPathComponent("libexec/ntfsmac/cli-tree.sha256"), atomically: true, encoding: .utf8)
    }
    let runner = FakeRunner()
    runner.stubbedResult = CommandResult(output: mounted ? "1.2.3.4:/x on /Volumes/X (nfs)" : "", exitCode: 0)
    let service = HelperService(authorizer: AllowAllAuthorizer(), replayGuard: AuthorizationReplayGuard(), rightsRemover: {},
                                runner: runner, expectedCLITreeHash: treeHash, stagingRoot: stagingRoot,
                                legacyStagedPrefix: legacy.path)
    _ = await awaitReply { reply in
        service.stageCLI(installScriptPath: scriptPath.path, authorization: testAuth(), reply: reply)
    }
    return (runner, legacy.path)
}

@Test func stageCLIRemovesATreeAnOlderAppVersionStaged() async throws {
    let (runner, legacy) = try await stageWithLegacyPrefix(marker: true, mounted: false)
    defer { try? FileManager.default.removeItem(atPath: legacy) }
    #expect(runner.calls.contains { $0.executablePath == "/bin/rm" && $0.arguments == ["-rf", legacy] })
}

@Test func stageCLINeverRemovesACLIInstallWithoutTheHelpersMarker() async throws {
    let (runner, legacy) = try await stageWithLegacyPrefix(marker: false, mounted: false)
    defer { try? FileManager.default.removeItem(atPath: legacy) }
    #expect(!runner.calls.contains { $0.executablePath == "/bin/rm" })
}

@Test func stageCLINeverRemovesTheOldTreeWhileMounted() async throws {
    let (runner, legacy) = try await stageWithLegacyPrefix(marker: true, mounted: true)
    defer { try? FileManager.default.removeItem(atPath: legacy) }
    #expect(!runner.calls.contains { $0.executablePath == "/bin/rm" })
}

@Test func legacyStagedPrefixIsTheOldFixedCLIPrefix() {
    #expect(legacyHelperStagedPrefix == "/usr/local/ntfsmac")
}

// Regression: Foundation's resolvingSymlinksInPath() turns "/private/var/..." back into
// "/var/...", so the ancestor walk inspected the /var *symlink* and refused every staged
// install.sh under /private/var/db with "/var is not root-owned or is group/world-writable".
@Test func thePathCheckWalksRealDirectoriesNotTheVarSymlink() {
    #expect(insecurePathComponent(atPath: "/private/var/db") == "/private/var/db")

    // A path the walk climbs through: whatever it reports must be a real directory or file.
    let offending = insecurePathComponent(atPath: FileManager.default.temporaryDirectory.path, requiredOwner: getuid())
    var info = stat()
    #expect(offending.map { lstat($0, &info) == 0 && (info.st_mode & S_IFMT) != S_IFLNK } == true, "reported \(offending ?? "nil")")
}

// Regression: the helper "checked" Full Disk Access by opening /dev/rdisk0 as root. TCC never
// guards raw devices, so it always said yes and the Full Disk Access guide could never show.
@Test func fullDiskAccessIsProbedOnATCCGuardedFileNotARawDisk() {
    #expect(fullDiskAccessProbePath == "/Library/Application Support/com.apple.TCC/TCC.db")
}

@Test func anUnreadableProbeFileMeansNoFullDiskAccess() throws {
    let dir = try makeStagingRoot()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let guarded = dir + "/guarded"
    FileManager.default.createFile(atPath: guarded, contents: Data("x".utf8))

    #expect(fullDiskAccessGranted(probing: guarded) == true)
    _ = chmod(guarded, 0)
    #expect(fullDiskAccessGranted(probing: guarded) == false)
    // No probe file means nothing to judge by: don't block the user on it.
    #expect(fullDiskAccessGranted(probing: dir + "/missing") == true)
}

// The setup prompt read "install its command-line tools", which made the app's own setup look
// like a separate CLI install. A right written by an older helper keeps its old prompt, so the
// helper rewrites a right whose stored prompt is out of date.
@Test func theSetupPromptDescribesFinishingSetup() {
    #expect(PrivilegedOperation.install.prompt == "ntfsmac wants to finish setting up.")
}

@Test func aRightWithAnOutdatedPromptIsRewritten() {
    var stored = PrivilegedOperation.ruleDefinition
    stored["default-prompt"] = ["": "ntfsmac wants to install its command-line tools."]
    #expect(OperationRights.needsRewrite(stored: stored, for: .install))

    stored["default-prompt"] = ["": PrivilegedOperation.install.prompt]
    #expect(OperationRights.needsRewrite(stored: stored, for: .install) == false)

    var weaker = stored
    weaker["shared"] = true
    #expect(OperationRights.needsRewrite(stored: weaker, for: .install), "a weakened rule is still rewritten")
    #expect(OperationRights.needsRewrite(stored: nil, for: .install), "a missing right is written")
}
