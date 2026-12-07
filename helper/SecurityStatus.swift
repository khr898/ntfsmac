import Foundation

/// One security_* state token, exactly as `cli/lib/security-transaction.sh` writes it.
public enum SecurityState: String, Codable, Sendable {
    case enforced, notEnforced, notRequired, unknown
}

/// Parsed per-session security status (`security-status.sh` output, or the same lines inside
/// `ntfsmac mount` output). Only fixed tokens ever reach here: no addresses, interfaces, anchors.
public struct SecuritySessionStatus: Codable, Equatable, Sendable {
    public var privateLink: SecurityState
    public var vpnRoute: SecurityState
    public var pfPolicy: SecurityState
    public var overall: SecurityState
    /// Key: "private_link" | "vpn_route" | "pf_policy" | "overall"; value: `^[A-Z0-9_]+$` code.
    public var reasons: [String: String]

    public init(
        privateLink: SecurityState = .unknown,
        vpnRoute: SecurityState = .unknown,
        pfPolicy: SecurityState = .unknown,
        overall: SecurityState = .unknown,
        reasons: [String: String] = [:]
    ) {
        self.privateLink = privateLink
        self.vpnRoute = vpnRoute
        self.pfPolicy = pfPolicy
        self.overall = overall
        self.reasons = reasons
    }

    /// Every field unknown: the state the GUI shows when the helper can't be asked.
    public static let unknown = SecuritySessionStatus()
}

public enum SecurityStatusParser {
    // Whole-line match only. Anything else (extra words, lower-case reasons, shell
    // metacharacters, leading spaces) is ignored, so the field stays `.unknown`.
    private static let linePattern = try! NSRegularExpression(
        pattern: "^security_(private_link|vpn_route|pf_policy|overall)=(enforced|notEnforced|notRequired|unknown) reason=([A-Z0-9_]+)$"
    )

    /// Returns nil only when no valid line is present. A repeated key keeps its last value.
    public static func parse(_ output: String) -> SecuritySessionStatus? {
        var status = SecuritySessionStatus()
        var matched = false
        for line in output.split(omittingEmptySubsequences: true, whereSeparator: \.isNewline) {
            let text = String(line)
            let range = NSRange(text.startIndex..., in: text)
            guard let match = linePattern.firstMatch(in: text, range: range),
                  let keyRange = Range(match.range(at: 1), in: text),
                  let stateRange = Range(match.range(at: 2), in: text),
                  let reasonRange = Range(match.range(at: 3), in: text),
                  let state = SecurityState(rawValue: String(text[stateRange]))
            else { continue }
            let key = String(text[keyRange])
            switch key {
            case "private_link": status.privateLink = state
            case "vpn_route": status.vpnRoute = state
            case "pf_policy": status.pfPolicy = state
            default: status.overall = state
            }
            status.reasons[key] = String(text[reasonRange])
            matched = true
        }
        return matched ? status : nil
    }
}
