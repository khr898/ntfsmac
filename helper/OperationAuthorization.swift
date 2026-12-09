import Foundation
import Security
import CryptoKit

// Per-operation authorization (T12a, maintainer decision D2: privilege is granted per task, never
// kept). How it works, briefly:
//   1. The root helper defines one Authorization Services *right* per privileged operation
//      (`com.khr898.ntfsmac.mount`, …) whose rule demands an admin's password every time
//      (`shared=false`: never reused by another request; `timeout=30` only so the helper can check
//      the grant it was handed) and is never satisfied just by being root (`allow-root=false`).
//   2. Before a privileged call the GUI asks macOS for that right. macOS shows its own password /
//      Touch ID sheet, then the GUI sends the 32-byte "external form" of the granted authorization
//      with the XPC call and destroys the authorization as soon as the reply arrives.
//   3. The helper turns the external form back into an AuthorizationRef and asks macOS, with no
//      UI allowed, whether it holds exactly the right for the method being called. It also refuses
//      to accept the same external form twice for the same operation.
// So an ad-hoc-signed impostor that reaches the Mach service (audit F1) still needs an admin to
// approve each individual action.

public enum PrivilegedOperation: String, CaseIterable, Sendable {
    case mount, unmount, install, remove, uninstall, teardown

    public var rightName: String { "com.khr898.ntfsmac.\(rawValue)" }

    /// Shown by macOS in the authorization sheet.
    public var prompt: String {
        switch self {
        case .mount: "ntfsmac wants to mount a drive."
        case .unmount: "ntfsmac wants to unmount a drive."
        case .install: "ntfsmac wants to finish setting up."
        case .remove: "ntfsmac wants to remove its command-line tools and cached files."
        case .uninstall: "ntfsmac wants to remove its privileged helper."
        case .teardown: "ntfsmac wants to clean up network protection for a drive."
        }
    }

    /// Authorization rule for every ntfsmac right: an admin must authenticate, the credential stays
    /// inside the one authorization the GUI made for this action (`shared=false`, so another request
    /// always asks again), and a root caller gets no shortcut. `timeout` is Apple's
    /// authenticate-admin-nonshared value: long enough for the helper's no-UI check of the grant it
    /// was handed (`timeout=0` made the credential single-use, so that check always failed); the GUI
    /// destroys the authorization after its call and the helper accepts each grant once.
    public static let credentialTimeout = 30

    public static var ruleDefinition: [String: Any] { [
        "class": "user",
        "group": "admin",
        "authenticate-user": true,
        "shared": false,
        "timeout": credentialTimeout,
        "allow-root": false,
        "version": 1,
        "comment": "ntfsmac: one administrator approval per privileged action (D2).",
    ] }
}

/// Helper side: does this external form hold `operation`'s right? Must never show UI.
public protocol AuthorizationVerifying: Sendable {
    func verify(_ operation: PrivilegedOperation, externalForm: Data) -> Bool
}

/// Reads and (re)writes the authorization database entries for ntfsmac's rights.
public enum OperationRights {
    /// True when the right exists with exactly our rule's security-relevant fields. Anyone may
    /// *add* a right to the authorization database (`config.add.` is open), so a right that was
    /// pre-created by someone else with a weaker rule must not be trusted.
    public static func isConfigured(_ operation: PrivilegedOperation) -> Bool {
        var definition: CFDictionary?
        guard AuthorizationRightGet(operation.rightName, &definition) == errAuthorizationSuccess,
              let dict = definition as? [String: Any] else { return false }
        return matchesRule(dict)
    }

    public static func matchesRule(_ dict: [String: Any]) -> Bool {
        (dict["class"] as? String) == "user"
            && (dict["group"] as? String) == "admin"
            && (dict["authenticate-user"] as? Bool) == true
            && (dict["shared"] as? Bool) == false
            && (dict["timeout"] as? Int) == PrivilegedOperation.credentialTimeout
            && (dict["allow-root"] as? Bool) == false
    }

    /// Writes our rule (root only). Returns whether the right now matches it.
    @discardableResult
    public static func configure(_ operation: PrivilegedOperation) -> Bool {
        var ref: AuthorizationRef?
        guard AuthorizationCreate(nil, nil, [], &ref) == errAuthorizationSuccess, let ref else { return false }
        defer { AuthorizationFree(ref, []) }
        _ = AuthorizationRightSet(
            ref,
            operation.rightName,
            PrivilegedOperation.ruleDefinition as CFDictionary,
            operation.prompt as CFString,
            nil,
            nil
        )
        return isConfigured(operation)
    }

    public static func ensureConfigured(_ operation: PrivilegedOperation) -> Bool {
        isConfigured(operation) || configure(operation)
    }

    /// Missing, weakened, or written with an older prompt. The prompt only changes the text
    /// macOS shows; the per-call check (`ensureConfigured`) still looks at the rule alone.
    public static func needsRewrite(stored: [String: Any]?, for operation: PrivilegedOperation) -> Bool {
        guard let stored, matchesRule(stored) else { return true }
        let prompt = (stored["default-prompt"] as? [String: String])?[""]
        return prompt != operation.prompt
    }

    /// At helper start: writes any right that is missing, weakened, or carries an old prompt.
    public static func configureAll() {
        for operation in PrivilegedOperation.allCases {
            var definition: CFDictionary?
            let stored = AuthorizationRightGet(operation.rightName, &definition) == errAuthorizationSuccess
                ? definition as? [String: Any] : nil
            if needsRewrite(stored: stored, for: operation) { _ = configure(operation) }
        }
    }

    /// Best effort, for `uninstallHelper`.
    public static func removeAll() {
        var ref: AuthorizationRef?
        guard AuthorizationCreate(nil, nil, [], &ref) == errAuthorizationSuccess, let ref else { return }
        defer { AuthorizationFree(ref, []) }
        for operation in PrivilegedOperation.allCases {
            _ = AuthorizationRightRemove(ref, operation.rightName)
        }
    }
}

/// The production verifier.
public struct SystemAuthorizationVerifier: AuthorizationVerifying {
    public init() {}

    public func verify(_ operation: PrivilegedOperation, externalForm: Data) -> Bool {
        guard externalForm.count == Int(kAuthorizationExternalFormLength) else { return false }
        // A right missing or weakened in the database fails closed.
        guard OperationRights.ensureConfigured(operation) else { return false }

        var external = AuthorizationExternalForm()
        withUnsafeMutableBytes(of: &external) { $0.copyBytes(from: externalForm) }
        var ref: AuthorizationRef?
        guard AuthorizationCreateFromExternalForm(&external, &ref) == errAuthorizationSuccess, let ref else {
            return false
        }
        // Not `.destroyRights`: one GUI authorization may carry two rights for one user action
        // (Uninstall = remove + uninstall). The GUI destroys the rights after its last call.
        defer { AuthorizationFree(ref, []) }

        return operation.rightName.withCString { name -> Bool in
            var item = AuthorizationItem(name: name, valueLength: 0, value: nil, flags: 0)
            return withUnsafeMutablePointer(to: &item) { itemPointer -> Bool in
                var rights = AuthorizationRights(count: 1, items: itemPointer)
                // `.extendRights` without `.interactionAllowed`: succeeds only if the GUI's
                // authorization already holds this right; never prompts from the daemon.
                return AuthorizationCopyRights(ref, &rights, nil, [.extendRights], nil) == errAuthorizationSuccess
            }
        }
    }
}

/// Each external form is accepted at most once per operation, across every connection to this
/// helper process. The helper exits when idle (T12c), so the set stays small.
public final class AuthorizationReplayGuard: @unchecked Sendable {
    public static let shared = AuthorizationReplayGuard()

    private let lock = NSLock()
    private var used = Set<Data>()

    public init() {}

    /// Atomically records the (external form, operation) pair; false if it was already used.
    public func claim(externalForm: Data, operation: PrivilegedOperation) -> Bool {
        var hasher = SHA256()
        hasher.update(data: externalForm)
        hasher.update(data: Data(operation.rawValue.utf8))
        let key = Data(hasher.finalize())
        lock.lock()
        defer { lock.unlock() }
        return used.insert(key).inserted
    }
}
