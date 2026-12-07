import Testing
import HelperShared
@testable import NtfsmacGUI

// GUI-PLAN.md v1 feature 5. The critical safety property: only `.enforced`/`.notRequired` from
// the parser ever render a ✓; everything else is a ✗ (or a spinner while the first fetch runs).

@Test func enforcedShowsGreenCheckmark() {
    let style = SecurityIndicator.style(for: .enforced, label: "Network isolated")
    #expect(style.symbolName == "checkmark.circle.fill")
    #expect(style.color == .ntfsGreen)
    #expect(style.label == "Network isolated")
    #expect(style.text == "Network isolated: enforced")
}

@Test func notRequiredShowsGreenCheckmark() {
    let style = SecurityIndicator.style(for: .notRequired, label: "pf rules skipped (Private Relay kept)")
    #expect(style.symbolName == "checkmark.circle.fill")
    #expect(style.color == .ntfsGreen)
    #expect(style.text == "pf rules skipped (Private Relay kept): not required")
}

@Test func notEnforcedNeverShowsCheckmarkOrGreen() {
    let style = SecurityIndicator.style(for: .notEnforced, label: "Network isolated")
    #expect(style.symbolName == "xmark.circle.fill")
    #expect(style.color == .ntfsRed)
    #expect(style.text == "Network isolated: not enforced")
}

@Test func unknownNeverShowsCheckmarkOrGreen() {
    let style = SecurityIndicator.style(for: .unknown, label: "pf firewall rules loaded")
    #expect(style.symbolName == "xmark.circle")
    #expect(style.color != .ntfsGreen)
    #expect(style.label == "pf firewall rules loaded (couldn't verify)")
    #expect(style.text.hasSuffix(": unknown"))
}

@Test func loadingShowsProgressNotAGlyph() {
    let style = SecurityIndicator.style(for: .loading, label: "Network isolated")
    #expect(style.showsProgress)
    #expect(!style.symbolName.hasPrefix("checkmark"))
    #expect(style.color != .ntfsGreen)
}

@Test func allNonEnforcedStatusesAreDistinguishableFromEachOther() {
    let notEnforced = SecurityIndicator.style(for: .notEnforced, label: "X")
    let unknown = SecurityIndicator.style(for: .unknown, label: "X")
    #expect(notEnforced.symbolName != unknown.symbolName)
    #expect(notEnforced.color != unknown.color)
}

@Test func statusMapsOneToOneFromTheSharedParserState() {
    #expect(SecurityIndicatorStatus(SecurityState.enforced) == .enforced)
    #expect(SecurityIndicatorStatus(SecurityState.notEnforced) == .notEnforced)
    #expect(SecurityIndicatorStatus(SecurityState.notRequired) == .notRequired)
    #expect(SecurityIndicatorStatus(SecurityState.unknown) == .unknown)
}

@MainActor
@Test func viewRendersExactlyTwoRowsAndNeverMentionsVPN() {
    for pf in [SecurityIndicatorStatus.enforced, .notRequired, .notEnforced, .unknown, .loading] {
        let view = SecurityIndicatorsView(
            isolatedNetwork: SecurityRowModel(status: .notEnforced, help: nil),
            pfRulesLoaded: SecurityRowModel(status: pf, help: nil)
        )
        #expect(view.rows.count == 2)
        for row in view.rows {
            #expect(!row.style.label.contains("VPN"))
            #expect(!row.style.text.contains("VPN"))
        }
    }
}

@MainActor
@Test func privateRelayPFRowUsesItsOwnLabel() {
    let view = SecurityIndicatorsView(
        isolatedNetwork: SecurityRowModel(status: .enforced, help: nil),
        pfRulesLoaded: SecurityRowModel(status: .notRequired, help: nil)
    )
    #expect(view.rows[0].style.label == "Network isolated")
    #expect(view.rows[1].style.label == "pf rules skipped (Private Relay kept)")
}

@Test func securityHideAndShowChangePresentationOnly() {
    var presentation = SecurityIndicatorsPresentation()
    #expect(presentation.isVisible)
    presentation.hide()
    #expect(!presentation.isVisible)
    presentation.show()
    #expect(presentation.isVisible)
}
