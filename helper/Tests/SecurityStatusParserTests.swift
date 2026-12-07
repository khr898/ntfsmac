import Foundation
import Testing
@testable import HelperShared

private let fourLines = """
security_private_link=enforced reason=PRIVATE_VMNET_SOFT
security_vpn_route=notRequired reason=ROUTE_ALREADY_PRIVATE
security_pf_policy=enforced reason=PF_EVALUATED
security_overall=enforced reason=SECURITY_ENFORCED
"""

@Test func parsesTheFourLineContract() throws {
    let status = try #require(SecurityStatusParser.parse(fourLines))
    #expect(status.privateLink == .enforced)
    #expect(status.vpnRoute == .notRequired)
    #expect(status.pfPolicy == .enforced)
    #expect(status.overall == .enforced)
    #expect(status.reasons == [
        "private_link": "PRIVATE_VMNET_SOFT",
        "vpn_route": "ROUTE_ALREADY_PRIVATE",
        "pf_policy": "PF_EVALUATED",
        "overall": "SECURITY_ENFORCED",
    ])
}

@Test func missingLinesBecomeUnknown() throws {
    let status = try #require(SecurityStatusParser.parse("security_pf_policy=notEnforced reason=PF_ANCHOR_MISSING"))
    #expect(status.pfPolicy == .notEnforced)
    #expect(status.privateLink == .unknown)
    #expect(status.vpnRoute == .unknown)
    #expect(status.overall == .unknown)
    #expect(status.reasons == ["pf_policy": "PF_ANCHOR_MISSING"])
}

@Test func junkYieldsNil() {
    #expect(SecurityStatusParser.parse("") == nil)
    #expect(SecurityStatusParser.parse("hello\nworld\n\u{0}\u{7f}") == nil)
    #expect(SecurityStatusParser.parse("security_teardown=enforced reason=SESSION_REMOVED") == nil)
}

@Test func unknownStateTokenIsRejected() {
    #expect(SecurityStatusParser.parse("security_pf_policy=great reason=PF_EVALUATED") == nil)
}

@Test func injectionShapedLinesAreRejected() throws {
    let output = """
    security_pf_policy=enforced reason=X; rm -rf /
    security_private_link=enforced reason=lower_case
    security_vpn_route=enforced reason=OK extra
     security_overall=enforced reason=SECURITY_ENFORCED
    security_overall=notEnforced reason=SECURITY_INCOMPLETE
    """
    let status = try #require(SecurityStatusParser.parse(output))
    #expect(status.pfPolicy == .unknown)
    #expect(status.privateLink == .unknown)
    #expect(status.vpnRoute == .unknown)
    #expect(status.overall == .notEnforced)
    #expect(status.reasons == ["overall": "SECURITY_INCOMPLETE"])
}

@Test func parsesStatusOutOfNoisyMountOutput() throws {
    let output = """
    mount: starting VM for disk4s4
    security_prepare=enforced reason=PREMOUNT_TRANSPORT_MEASURED
    \(fourLines)
    mounted /dev/disk4s4 at /Volumes/Data
    """
    let status = try #require(SecurityStatusParser.parse(output))
    #expect(status.privateLink == .enforced)
    #expect(status.overall == .enforced)
}

@Test func statusRoundTripsThroughCodable() throws {
    let status = try #require(SecurityStatusParser.parse(fourLines))
    let data = try JSONEncoder().encode(status)
    #expect(try JSONDecoder().decode(SecuritySessionStatus.self, from: data) == status)
}
