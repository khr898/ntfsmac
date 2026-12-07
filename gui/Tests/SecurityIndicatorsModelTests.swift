import Foundation
import Testing
import HelperShared
@testable import NtfsmacGUI

private func mounted(
    _ id: String,
    _ security: SecuritySessionStatus?
) -> MountedDrive {
    var drive = MountedDrive(
        drive: Drive(identifier: id, fsType: "ntfs", label: id, size: "1 GB"),
        mountPoint: "/Volumes/\(id)",
        isReadOnly: false,
        isDirty: false
    )
    drive.security = security
    return drive
}

private func status(
    _ privateLink: SecurityState,
    _ vpnRoute: SecurityState,
    _ pf: SecurityState,
    reasons: [String: String] = [:]
) -> SecuritySessionStatus {
    SecuritySessionStatus(privateLink: privateLink, vpnRoute: vpnRoute, pfPolicy: pf, overall: .unknown, reasons: reasons)
}

@Test func enforcedLinkAndRouteNotRequiredIsIsolated() {
    let rows = SecurityIndicatorsModel.aggregate([mounted("disk4s4", status(.enforced, .notRequired, .enforced))])
    #expect(rows.networkIsolated.status == .enforced)
    #expect(rows.networkIsolated.help == nil)
    #expect(rows.pfRulesLoaded.status == .enforced)
    #expect(rows.pfRulesLoaded.help == nil)
}

@Test func aCapturedRouteBreaksIsolationEvenThoughTheVPNRowIsGone() {
    let rows = SecurityIndicatorsModel.aggregate([mounted("disk4s4", status(
        .enforced, .notEnforced, .enforced, reasons: ["vpn_route": "VPN_CAPTURED_AFTER_MOUNT"]
    ))])
    #expect(rows.networkIsolated.status == .notEnforced)
    #expect(rows.networkIsolated.help == "A VPN is routing drive traffic outside the private link")
}

@Test func anUnverifiedPrivateLinkIsNeverIsolated() {
    let rows = SecurityIndicatorsModel.aggregate([mounted("disk4s4", status(.unknown, .enforced, .enforced))])
    #expect(rows.networkIsolated.status == .unknown)
}

@Test func aNotRequiredPrivateLinkTokenIsNotTrustedAsIsolation() {
    let rows = SecurityIndicatorsModel.aggregate([mounted("disk4s4", status(.notRequired, .enforced, .enforced))])
    #expect(rows.networkIsolated.status == .unknown)
}

@Test func privateRelayKeepsThePFRowGreen() {
    let rows = SecurityIndicatorsModel.aggregate([mounted("disk4s4", status(.enforced, .notRequired, .notRequired))])
    #expect(rows.pfRulesLoaded.status == .notRequired)
}

@Test func aMissingAnchorShowsAHumanHint() {
    let rows = SecurityIndicatorsModel.aggregate([mounted("disk4s4", status(
        .enforced, .notRequired, .notEnforced, reasons: ["pf_policy": "PF_ANCHOR_MISSING"]
    ))])
    #expect(rows.pfRulesLoaded.status == .notEnforced)
    #expect(rows.pfRulesLoaded.help == "The firewall rules for this drive were removed after mounting")
}

@Test func anUnmappedReasonPointsAtDiagnose() {
    let rows = SecurityIndicatorsModel.aggregate([mounted("disk4s4", status(
        .enforced, .notRequired, .notEnforced, reasons: ["pf_policy": "SOMETHING_NEW"]
    ))])
    #expect(rows.pfRulesLoaded.help == "See Diagnose for details")
}

@Test func worstStateWinsAcrossDrivesWithAPerDriveTooltip() throws {
    let rows = SecurityIndicatorsModel.aggregate([
        mounted("disk4s4", status(.enforced, .notRequired, .enforced)),
        mounted("disk5s1", status(.enforced, .notRequired, .notEnforced, reasons: ["pf_policy": "PF_DISABLED"])),
    ])
    #expect(rows.networkIsolated.status == .enforced)
    #expect(rows.networkIsolated.help == nil)
    #expect(rows.pfRulesLoaded.status == .notEnforced)
    let help = try #require(rows.pfRulesLoaded.help)
    #expect(help.contains("disk4s4: enforced"))
    #expect(help.contains("disk5s1: not enforced"))
    #expect(help.contains("The macOS packet filter was turned off after mounting"))
}

@Test func worstOrderIsNotEnforcedUnknownLoadingNotRequiredEnforced() {
    #expect(SecurityIndicatorsModel.worst(.notEnforced, .unknown) == .notEnforced)
    #expect(SecurityIndicatorsModel.worst(.unknown, .loading) == .unknown)
    #expect(SecurityIndicatorsModel.worst(.loading, .notRequired) == .loading)
    #expect(SecurityIndicatorsModel.worst(.notRequired, .enforced) == .notRequired)
}

@Test func noDrivesIsUnknown() {
    let rows = SecurityIndicatorsModel.aggregate([])
    #expect(rows.networkIsolated.status == .unknown)
    #expect(rows.pfRulesLoaded.status == .unknown)
}

@Test func aDriveWithoutDataIsLoadingOnlyWhileItsFetchRuns() {
    let drive = mounted("disk4s4", nil)
    #expect(SecurityIndicatorsModel.aggregate([drive], loading: ["disk4s4"]).networkIsolated.status == .loading)
    #expect(SecurityIndicatorsModel.aggregate([drive]).networkIsolated.status == .unknown)
}

// MARK: - MountController wiring

private final class SecurityFakeHelper: HelperMounting, MountSnapshotProviding, SecurityStatusProviding {
    var mountOutput = "mounted"
    var statusResult: Result<CommandResult, Error> = .success(CommandResult(output: "", exitCode: 0))
    private(set) var statusCalls: [String] = []
    private var mountedDevices: [String] = []

    func mount(device: String, driver: FsDriver, mountPoint: String?, readOnly: Bool, performance: Bool, recoveryKey: String?) async throws -> CommandResult {
        mountedDevices.append(device)
        return CommandResult(output: mountOutput, exitCode: 0)
    }

    func unmount(target: String) async throws -> CommandResult {
        CommandResult(output: "", exitCode: 0)
    }

    func snapshot() async -> MountSnapshot {
        MountSnapshot(mounts: mountedDevices.map {
            ObservedMount(deviceIdentifier: $0, mountPoint: "/Volumes/\($0)", fsDriver: "ntfs-3g", isReadOnly: false)
        })
    }

    func securityStatus(device: String) async throws -> CommandResult {
        statusCalls.append(device)
        return try statusResult.get()
    }
}

private struct NotReadOnly: MountReadOnlyChecking {
    func isAnyNfsMountReadOnly() async -> Bool { false }
}

private let sample = Drive(identifier: "disk4s4", fsType: "ntfs", label: "Data", size: "1 GB")

private let enforcedLines = """
security_private_link=enforced reason=PRIVATE_VMNET_SOFT
security_vpn_route=notRequired reason=ROUTE_ALREADY_PRIVATE
security_pf_policy=enforced reason=PF_EVALUATED
security_overall=enforced reason=SECURITY_ENFORCED
"""

@MainActor
@Test func mountOutputPopulatesSecurityWithoutASecondCall() async {
    let fake = SecurityFakeHelper()
    fake.mountOutput = "starting\n\(enforcedLines)\n/dev/disk4s4 was mounted as /Volumes/disk4s4"
    let controller = MountController(helper: fake, readOnlyChecker: NotReadOnly(), appState: AppState())
    await controller.mount(sample)
    #expect(controller.mountedDrives.first?.security?.overall == .enforced)
    #expect(fake.statusCalls.isEmpty)
}

@MainActor
@Test func securityIsKeptAcrossReconcile() async {
    let fake = SecurityFakeHelper()
    fake.mountOutput = enforcedLines
    let controller = MountController(helper: fake, readOnlyChecker: NotReadOnly(), appState: AppState())
    await controller.mount(sample)
    _ = await controller.reconcile(knownDrives: [sample])
    #expect(controller.mountedDrives.first?.security?.pfPolicy == .enforced)
}

@MainActor
@Test func refreshSecurityAsksTheHelperPerDrive() async {
    let fake = SecurityFakeHelper()
    let controller = MountController(helper: fake, readOnlyChecker: NotReadOnly(), appState: AppState())
    await controller.mount(sample)
    fake.statusResult = .success(CommandResult(output: enforcedLines.replacingOccurrences(
        of: "security_pf_policy=enforced reason=PF_EVALUATED",
        with: "security_pf_policy=notEnforced reason=PF_ANCHOR_MISSING"
    ), exitCode: 0))
    await controller.refreshSecurity()
    #expect(fake.statusCalls == ["disk4s4"])
    #expect(controller.mountedDrives.first?.security?.pfPolicy == .notEnforced)
}

@MainActor
@Test func helperFailureBecomesUnknownNotACrash() async {
    let fake = SecurityFakeHelper()
    fake.mountOutput = enforcedLines
    let controller = MountController(helper: fake, readOnlyChecker: NotReadOnly(), appState: AppState())
    await controller.mount(sample)
    fake.statusResult = .failure(HelperClientError.helper("selector not recognized"))
    await controller.refreshSecurity()
    #expect(controller.mountedDrives.first?.security == .unknown)
}

@MainActor
@Test func noStateOutputBecomesUnknown() async {
    let fake = SecurityFakeHelper()
    let controller = MountController(helper: fake, readOnlyChecker: NotReadOnly(), appState: AppState())
    await controller.mount(sample)
    fake.statusResult = .success(CommandResult(output: "", exitCode: 3))
    await controller.refreshSecurity()
    #expect(controller.mountedDrives.first?.security == .unknown)
}
