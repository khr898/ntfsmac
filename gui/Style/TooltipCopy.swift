/// Centralized, concise native-help copy. Keeping pointer help separate from accessibility labels
/// prevents tooltips from becoming the only explanation available to VoiceOver users.
public enum TooltipCopy {
    public enum Control: CaseIterable, Sendable {
        case back
        case settings
        case refresh
        case diagnose
        case mount
        case unmount
        case mountReadWriteAnyway
        case performanceMode
        case performanceBadge
        case hideSecurity
        case showSecurity
        case quit
    }

    public static func text(for control: Control) -> String {
        switch control {
        case .back:
            "Return to the main popover"
        case .settings:
            "Open Settings"
        case .refresh:
            "Scan again for supported drives"
        case .diagnose:
            "Check runtime components and the private network"
        case .mount:
            "Mount this NTFS drive using the configured defaults"
        case .unmount:
            "Safely unmount this drive and tear down its private network"
        case .mountReadWriteAnyway:
            "Retry read/write mounting despite the unclean journal warning"
        case .performanceMode:
            "Faster writes; recent writes can be lost if unplugged before eject"
        case .performanceBadge:
            "Mounted in performance mode — eject before unplugging"
        case .hideSecurity:
            "Hide security status without changing the mount or helper"
        case .showSecurity:
            "Show security status"
        case .quit:
            "Quit ntfsmac and tear down its private network"
        }
    }

    /// Short human hint for a ✗ SECURITY row. Only fixed reason codes reach here; never shows an
    /// address or interface.
    public static func securityHint(forReason code: String?) -> String {
        switch code {
        case "PF_ANCHOR_MISSING":
            "The firewall rules for this drive were removed after mounting"
        case "PF_DISABLED":
            "The macOS packet filter was turned off after mounting"
        case "PF_UNAVAILABLE", "PF_ENABLE_FAILED", "PF_LOAD_FAILED", "PF_EVALUATED_PATH_MISSING",
             "PF_ROOT_INSPECTION_FAILED", "PF_MEASUREMENT_FAILED":
            "The firewall rules for this drive couldn't be loaded"
        case "PF_SKIPPED_UNSAFE_MOUNT", "NFS_SOFT_UNPROVEN":
            "This mount isn't on the protected private link"
        case "BRIDGE_NOT_FOUND":
            "The private network link to the drive wasn't found"
        case "MOUNT_NOT_OBSERVED":
            "The drive's network mount couldn't be seen"
        case "VPN_CAPTURED_AFTER_MOUNT", "ROUTE_DRIFTED", "ROUTE_NOT_PRIVATE", "ROUTE_ADD_FAILED",
             "ROUTE_MEASUREMENT_FAILED":
            "A VPN is routing drive traffic outside the private link"
        case "STATE_ENTRY_UNSAFE", "STATE_INVALID":
            "The recorded security state couldn't be read safely"
        default:
            "See Diagnose for details"
        }
    }

    /// One line of the per-drive tooltip shown when mounted drives disagree.
    public static func securityDriveLine(id: String, state: String) -> String {
        "\(id): \(state)"
    }

    public static func status(for state: MountState) -> String {
        switch state {
        case .idle: "Idle — no supported drive is mounted"
        case .mounting: "Mount in progress"
        case .mountedReadWrite: "All mounted drives are read/write"
        case .mountedReadOnly: "At least one mounted drive is read-only"
        case .mountedReadOnlyDirty: "At least one mounted NTFS drive has an unclean journal"
        case .mountedUnknown: "Mounted state needs independent host verification"
        case .error: "ntfsmac needs attention"
        }
    }

    public static func diagnosticExplanation(for rowID: String) -> String {
        switch rowID {
        case "binaries":
            "The four runtime components required by ntfsmac"
        case "quarantine":
            "Whether macOS quarantine can block a required runtime component"
        case "kernel":
            "Whether the installed kernel bundle matches the version tested by the project"
        case "bridge":
            "The private host-only network used for NFS traffic to the microVM"
        case "transport":
            "Whether active NFS traffic matches the required private vmnet path"
        default:
            "Diagnostic status"
        }
    }
}
