import Foundation
import Security
import Testing
import HelperShared
@testable import NtfsmacGUI

// First setup used to ask for the administrator password twice: once to install the helper, and
// again for the setup step. The install's approval is now carried over to that one setup step.

private final class FreeLog: @unchecked Sendable {
    private let lock = NSLock()
    private var refs: [AuthorizationRef] = []
    func record(_ ref: AuthorizationRef) { lock.withLock { refs.append(ref) } }
    var freed: [AuthorizationRef] { lock.withLock { refs } }
}

private final class Clock: @unchecked Sendable {
    var now = Date(timeIntervalSince1970: 1_000)
}

nonisolated(unsafe) private let installRef = AuthorizationRef(bitPattern: 0xA11CE)!
nonisolated(unsafe) private let olderRef = AuthorizationRef(bitPattern: 0xB0B)!

@Test func theSetupStepTakesTheInstallApprovalExactlyOnce() {
    let log = FreeLog()
    let carry = SetupApprovalCarryOver(free: log.record, now: Date.init, scheduleExpiry: false)
    carry.deposit(installRef)

    #expect(carry.take(for: [.install]) == installRef)
    #expect(carry.take(for: [.install]) == nil, "a second action must ask for its own approval")
    #expect(log.freed.isEmpty, "the taker owns it now and frees it when its action ends")
}

@Test func noOtherActionCanUseTheInstallApproval() {
    let log = FreeLog()
    let carry = SetupApprovalCarryOver(free: log.record, now: Date.init, scheduleExpiry: false)
    carry.deposit(installRef)

    for other: [PrivilegedOperation] in [[.mount], [.unmount], [.uninstall], [.install, .mount]] {
        #expect(carry.take(for: other) == nil, "\(other) must not ride on the install approval")
    }
    #expect(carry.take(for: [.install]) == installRef, "and asking didn't use it up")
}

@Test func anUnusedInstallApprovalExpires() {
    let log = FreeLog()
    let clock = Clock()
    let carry = SetupApprovalCarryOver(free: log.record, now: { clock.now }, scheduleExpiry: false)
    carry.deposit(installRef)

    clock.now += SetupApprovalCarryOver.lifetime + 1

    #expect(carry.take(for: [.install]) == nil)
    #expect(log.freed == [installRef], "a stale approval is destroyed, not kept")
}

@Test func onlyTheNewestInstallApprovalIsKept() {
    let log = FreeLog()
    let carry = SetupApprovalCarryOver(free: log.record, now: Date.init, scheduleExpiry: false)
    carry.deposit(olderRef)
    carry.deposit(installRef)

    #expect(log.freed == [olderRef])
    #expect(carry.take(for: [.install]) == installRef)
}

@Test func theExpiryTimerDestroysAnUnclaimedApproval() async {
    let log = FreeLog()
    let carry = SetupApprovalCarryOver(free: log.record, now: Date.init, scheduleExpiry: true, lifetime: 0.05)
    carry.deposit(installRef)
    try? await Task.sleep(nanoseconds: 300_000_000)

    #expect(log.freed == [installRef])
    #expect(carry.take(for: [.install]) == nil)
}

@MainActor
@Test func aSuccessfulInstallLeavesItsApprovalForSetup() {
    let carry = SetupApprovalCarryOver(free: { _ in }, now: Date.init, scheduleExpiry: false)
    let log = FreeLog()
    let service = RealHelperInstallService(
        authorizationCreate: { (errAuthorizationSuccess, installRef) },
        authorizationFree: log.record,
        jobBless: { _, _, _, _ in true },
        jobCopyDictionary: { _, _ in [:] as CFDictionary },
        verificationPollDelayNanoseconds: 0,
        verificationMaxAttempts: 1,
        setupApproval: carry
    )

    #expect(service.bless(label: "com.khr898.ntfsmac.helper") == .installed)
    #expect(log.freed.isEmpty)
    #expect(carry.take(for: [.install]) == installRef)
}

@MainActor
@Test func aFailedInstallKeepsNothing() {
    let carry = SetupApprovalCarryOver(free: { _ in }, now: Date.init, scheduleExpiry: false)
    let log = FreeLog()
    let service = RealHelperInstallService(
        authorizationCreate: { (errAuthorizationSuccess, installRef) },
        authorizationFree: log.record,
        jobBless: { _, _, _, _ in false },
        jobCopyDictionary: { _, _ in nil },
        verificationPollDelayNanoseconds: 0,
        verificationMaxAttempts: 1,
        setupApproval: carry
    )

    #expect(service.bless(label: "com.khr898.ntfsmac.helper") != .installed)
    #expect(log.freed == [installRef])
    #expect(carry.take(for: [.install]) == nil)
}
