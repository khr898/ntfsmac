import HelperShared
import SwiftUI

/// GUI-PLAN.md v1 feature 5. Every value comes from the root mount transaction's reason-coded
/// state (`security-status.sh` via the helper, or the same lines in `ntfsmac mount` output).
/// `.unknown` exists so "no data" never renders as a pass; `.loading` covers only the first fetch.
public enum SecurityIndicatorStatus: Equatable, Sendable {
    case enforced
    /// PF row only: the user kept iCloud Private Relay, so ntfsmac deliberately loads no rules.
    case notRequired
    case notEnforced
    case unknown
    case loading

    public init(_ state: SecurityState) {
        switch state {
        case .enforced: self = .enforced
        case .notRequired: self = .notRequired
        case .notEnforced: self = .notEnforced
        case .unknown: self = .unknown
        }
    }
}

/// Presentation-only state. Hiding SECURITY never mutates a mount, helper, or measured status.
public struct SecurityIndicatorsPresentation: Equatable, Sendable {
    public private(set) var isVisible = true

    public init() {}
    public mutating func hide() { isVisible = false }
    public mutating func show() { isVisible = true }
}

public struct SecurityIndicatorStyle: Equatable {
    public let symbolName: String
    public let color: Color
    /// Visible row text.
    public let label: String
    /// Accessibility label: visible text + ": " + state word.
    public let text: String
    public let showsProgress: Bool

    // `fileprivate`, not the default memberwise init: the "never a false ✓" guarantee must be
    // compiler-enforced, not just true because nothing else in the module happens to call
    // `SecurityIndicator.style` today. Only that function (same file) can construct a value.
    fileprivate init(symbolName: String, color: Color, label: String, state: String, showsProgress: Bool = false) {
        self.symbolName = symbolName
        self.color = color
        self.label = label
        self.text = "\(label): \(state)"
        self.showsProgress = showsProgress
    }
}

/// A ✓ appears only for `.enforced`/`.notRequired`. `.notEnforced` and `.unknown` are both ✗,
/// told apart by fill and color so a failed check never looks like an unverifiable one.
public enum SecurityIndicator {
    public static func style(for status: SecurityIndicatorStatus, label: String) -> SecurityIndicatorStyle {
        switch status {
        case .enforced:
            return SecurityIndicatorStyle(symbolName: "checkmark.circle.fill", color: .ntfsGreen, label: label, state: "enforced")
        case .notRequired:
            return SecurityIndicatorStyle(symbolName: "checkmark.circle.fill", color: .ntfsGreen, label: label, state: "not required")
        case .notEnforced:
            return SecurityIndicatorStyle(symbolName: "xmark.circle.fill", color: .ntfsRed, label: label, state: "not enforced")
        case .unknown:
            return SecurityIndicatorStyle(symbolName: "xmark.circle", color: .secondary, label: "\(label) (couldn't verify)", state: "unknown")
        case .loading:
            return SecurityIndicatorStyle(symbolName: "", color: .secondary, label: label, state: "checking", showsProgress: true)
        }
    }
}

/// One SECURITY row: aggregated status plus an optional tooltip (✗ hint or per-drive list).
public struct SecurityRowModel: Equatable, Sendable {
    public var status: SecurityIndicatorStatus
    public var help: String?

    public init(status: SecurityIndicatorStatus, help: String?) {
        self.status = status
        self.help = help
    }
}

/// Pure mapping from per-drive security status to the two SECURITY rows.
public enum SecurityIndicatorsModel {
    private static func rank(_ status: SecurityIndicatorStatus) -> Int {
        switch status {
        case .notEnforced: 0
        case .unknown: 1
        case .loading: 2
        case .notRequired: 3
        case .enforced: 4
        }
    }

    /// Worse of two statuses: notEnforced < unknown < loading < notRequired < enforced.
    public static func worst(_ a: SecurityIndicatorStatus, _ b: SecurityIndicatorStatus) -> SecurityIndicatorStatus {
        rank(a) <= rank(b) ? a : b
    }

    /// "Network isolated" for one drive. The VPN row is gone from the UI, but a VPN that captured
    /// the guest route still breaks isolation, so the route state folds in here: ✓ only when the
    /// private link is enforced and the route is enforced or already private.
    static func networkIsolated(_ security: SecuritySessionStatus) -> (SecurityIndicatorStatus, String?) {
        // The transaction never reports notRequired for the private link; don't trust it as a pass.
        let link = security.privateLink == .notRequired ? .unknown : SecurityIndicatorStatus(security.privateLink)
        let route = SecurityIndicatorStatus(security.vpnRoute)
        if link == .enforced && (route == .enforced || route == .notRequired) {
            return (.enforced, nil)
        }
        return rank(link) <= rank(route)
            ? (link, security.reasons["private_link"])
            : (route, security.reasons["vpn_route"])
    }

    public static func aggregate(
        _ drives: [MountedDrive],
        loading: Set<String> = []
    ) -> (networkIsolated: SecurityRowModel, pfRulesLoaded: SecurityRowModel) {
        var network: [(id: String, status: SecurityIndicatorStatus, reason: String?)] = []
        var pf: [(id: String, status: SecurityIndicatorStatus, reason: String?)] = []
        for drive in drives {
            guard let security = drive.security else {
                let pending: SecurityIndicatorStatus = loading.contains(drive.id) ? .loading : .unknown
                network.append((drive.id, pending, nil))
                pf.append((drive.id, pending, nil))
                continue
            }
            let (status, reason) = networkIsolated(security)
            network.append((drive.id, status, reason))
            pf.append((drive.id, SecurityIndicatorStatus(security.pfPolicy), security.reasons["pf_policy"]))
        }
        return (row(network), row(pf))
    }

    private static func row(_ entries: [(id: String, status: SecurityIndicatorStatus, reason: String?)]) -> SecurityRowModel {
        guard let first = entries.first else { return SecurityRowModel(status: .unknown, help: nil) }
        let worstEntry = entries.dropFirst().reduce(first) { rank($1.status) < rank($0.status) ? $1 : $0 }
        var lines: [String] = []
        if Set(entries.map { rank($0.status) }).count > 1 {
            lines = entries.map { TooltipCopy.securityDriveLine(id: $0.id, state: stateWord($0.status)) }
        }
        if worstEntry.status == .notEnforced || worstEntry.status == .unknown {
            lines.append(TooltipCopy.securityHint(forReason: worstEntry.reason))
        }
        return SecurityRowModel(status: worstEntry.status, help: lines.isEmpty ? nil : lines.joined(separator: "\n"))
    }

    private static func stateWord(_ status: SecurityIndicatorStatus) -> String {
        switch status {
        case .enforced: "enforced"
        case .notRequired: "not required"
        case .notEnforced: "not enforced"
        case .unknown: "couldn't verify"
        case .loading: "checking"
        }
    }
}

/// Read-only display of the two SECURITY rows (VPN row removed by maintainer decision D3; its
/// failure still shows through "Network isolated").
public struct SecurityIndicatorsView: View {
    public let isolatedNetwork: SecurityRowModel
    public let pfRulesLoaded: SecurityRowModel
    public let onHide: (() -> Void)?

    public init(
        isolatedNetwork: SecurityRowModel,
        pfRulesLoaded: SecurityRowModel,
        onHide: (() -> Void)? = nil
    ) {
        self.isolatedNetwork = isolatedNetwork
        self.pfRulesLoaded = pfRulesLoaded
        self.onHide = onHide
    }

    /// The rows exactly as rendered, exposed so tests can assert on copy without view inspection.
    var rows: [(style: SecurityIndicatorStyle, help: String?)] {
        let pfLabel = pfRulesLoaded.status == .notRequired
            ? "pf rules skipped (Private Relay kept)"
            : "pf firewall rules loaded"
        return [
            (SecurityIndicator.style(for: isolatedNetwork.status, label: "Network isolated"), isolatedNetwork.help),
            (SecurityIndicator.style(for: pfRulesLoaded.status, label: pfLabel), pfRulesLoaded.help),
        ]
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            // `ui/prototype.html` comp lines 202-203/376-377 — same uppercase-tracked title
            // style `SpeedBar`'s "TRANSFER SPEED" uses.
            HStack {
                Text("SECURITY")
                    .font(.system(size: 10, weight: .semibold))
                    .tracking(1.1)
                    .foregroundStyle(.secondary.opacity(0.7))
                Spacer()
                if let onHide {
                    Button("Hide") { onHide() }
                        .buttonStyle(.textLink)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Hide Security")
                        .help(TooltipCopy.text(for: .hideSecurity))
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    rowView(row.style, help: row.help)
                }
            }
        }
    }

    @ViewBuilder
    private func rowView(_ style: SecurityIndicatorStyle, help: String?) -> some View {
        let content = HStack(spacing: 8) {
            ZStack {
                if style.showsProgress {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: style.symbolName)
                        .font(.system(size: 13))
                        .foregroundStyle(style.color)
                }
            }
            .frame(width: 15, height: 15)
            Text(style.label)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(style.text)
        if let help {
            content.help(help)
        } else {
            content
        }
    }
}

/// Compact re-entry point retained after SECURITY is hidden. It owns no operational state.
public struct HiddenSecurityIndicatorsView: View {
    public let onShow: () -> Void

    public init(onShow: @escaping () -> Void) {
        self.onShow = onShow
    }

    public var body: some View {
        HStack {
            Text("SECURITY")
                .font(.system(size: 10, weight: .semibold))
                .tracking(1.1)
                .foregroundStyle(.secondary.opacity(0.7))
            Spacer()
            Button("Show") { onShow() }
                .buttonStyle(.textLink)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
                .accessibilityLabel("Show Security")
                .help(TooltipCopy.text(for: .showSecurity))
        }
    }
}
