import Foundation
import Security
import Darwin
import CryptoKit

// Shared between the privileged helper (`ntfsmac-helper`) and the GUI client
// (`gui/Helper/HelperClient.swift`). PLAN.md §3: the XPC interface is the trust boundary —
// everything in this file is untrusted input until `validateDevice` / `isValidUnmountTarget`
// says otherwise, and the helper re-validates independently of whatever the GUI already checked.

/// PLAN.md L6 — device names are validated against this pattern before touching any shell
/// invocation, in both the CLI (`cli/lib/validate-device.sh`) and here, independently.
/// Accepts "diskNsM" (e.g. disk2s1) or "diskN" (e.g. disk4 for unpartitioned BitLocker/NTFS).
public let deviceNamePattern = "^disk[0-9]+(s[0-9]+)?$"

private let precompiledDeviceRegex: NSRegularExpression = {
    try! NSRegularExpression(pattern: deviceNamePattern)
}()

public func validateDevice(_ device: String) -> Bool {
    let range = NSRange(location: 0, length: device.utf16.count)
    return precompiledDeviceRegex.firstMatch(in: device, options: [], range: range) != nil
}

/// Shared `/Volumes/`-rooted path shape check: non-traversal, and — security review finding
/// (2026-07-13, CRITICAL, originally scoped to `mount`'s `mountPoint` only) — no shell
/// metacharacters, since the vendored `anylinuxfs::cmd_mount::mount()` splices this unescaped
/// into a `sh -c` string (`mount -t nfs ... "<mount_point>"` / the mirror unmount path) and a
/// value containing `"` can break out of that quoted argument. Security review finding
/// (2026-07-13, HIGH): `unmount`'s target got only the traversal check, not this blocklist,
/// despite feeding the same vendored mount/unmount code — nothing proved the unmount path
/// doesn't have the same unescaped-splice shape as mount's. Shared here so the two validators
/// can't drift apart again.
private func isValidVolumesPath(_ path: String) -> Bool {
    guard path.hasPrefix("/Volumes/"), !path.contains("..") else { return false }
    let forbidden = CharacterSet(charactersIn: "\"'`$\\;\n\r&|<>(){}*?~")
    return path.rangeOfCharacter(from: forbidden) == nil
}

/// `anylinuxfs unmount` (and our `cli/commands/unmount.sh` wrapper) accepts either a bare
/// `diskNsM` device or an already-resolved mount point — mirrors `unmount.sh`'s own comment.
/// A bare device still runs the full L6 regex; a path goes through `isValidVolumesPath`.
public func isValidUnmountTarget(_ target: String) -> Bool {
    if validateDevice(target) { return true }
    return isValidVolumesPath(target)
}

/// `mount`'s optional `mountPoint` — see `isValidVolumesPath`.
public func isValidMountPoint(_ path: String) -> Bool {
    isValidVolumesPath(path)
}

/// `stageCLI`'s input check — same discipline as `validateDevice`/`isValidUnmountTarget`
/// (never trust the caller). `build/package-app.sh` only ever produces one relative layout;
/// this string match is what pins the helper to running *that* script and nothing an
/// unprivileged caller could point elsewhere. `..` is rejected outright — a literal absolute
/// path suffix match already can't be satisfied by a traversal, but reject defense-in-depth
/// rather than rely solely on the suffix check.
public func isValidStageCLIPath(_ path: String) -> Bool {
    path.hasPrefix("/") && !path.contains("..") && path.hasSuffix("/Contents/Resources/cli-src/install.sh")
}

/// Deterministic content hash over every regular file under `directory` — sorted relative
/// paths, each file's SHA-256 digest folded in that order into one combined digest. Security
/// review finding (2026-07-12, CRITICAL): `isValidStageCLIPath`'s shape check alone doesn't
/// prove the caller-supplied `install.sh` is the genuine, untampered one this app shipped —
/// ad-hoc signing (L4) means `codesign -v` on the individual copied binaries only proves
/// internal self-consistency, not authenticity, and the XPC caller check (`ClientCallerPolicy`) can
/// be spoofed by any locally ad-hoc-signed process claiming the same identifier string. This
/// hash is what actually closes that gap: the *expected* value is compiled into this helper
/// binary at build time (`GeneratedCLIManifest.expectedTreeHashHex`, written by
/// `build/package-app.sh` before the shipped build, verified reproducible via a throwaway first
/// build pass using this exact function) — something only the trusted build pipeline can set,
/// not a caller of the XPC API, not even one that fully spoofs `ClientCallerPolicy`.
/// `stageCLI` recomputes this over the caller-supplied path's containing directory and refuses
/// to execute anything that doesn't match bit-for-bit.
public func computeTreeHash(at directory: URL) -> String? {
    guard let enumerator = FileManager.default.enumerator(
        at: directory.standardizedFileURL,
        includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
        options: [.skipsHiddenFiles]
    ) else { return nil }

    let prefix = directory.standardizedFileURL.path
    var relativePaths: [String] = []
    for case let fileURL as URL in enumerator {
        guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else {
            return nil
        }
        // Security review finding (2026-07-13, CRITICAL): the previous `isRegularFile`-only
        // filter silently excluded symlinks from the hash — their presence/target contributed
        // nothing to `actualHash`, so a symlink planted anywhere under `directory` (dereferenced
        // by `install.sh` or anything it sources) bypassed the tamper check entirely. Fail
        // closed instead: a build-generated `cli-src/` tree should never legitimately contain a
        // symlink, so any symlink here — file or directory — rejects the whole hash rather than
        // being silently skipped.
        if values.isSymbolicLink == true { return nil }
        guard values.isRegularFile == true else { continue }
        let path = fileURL.standardizedFileURL.path
        guard path.hasPrefix(prefix + "/") else { continue }
        relativePaths.append(String(path.dropFirst(prefix.count + 1)))
    }
    guard !relativePaths.isEmpty else { return nil }
    relativePaths.sort()

    var combined = SHA256()
    for relativePath in relativePaths {
        guard let data = FileManager.default.contents(atPath: directory.appendingPathComponent(relativePath).path) else { return nil }
        combined.update(data: Data(relativePath.utf8))
        combined.update(data: Data(SHA256.hash(data: data)))
    }
    return combined.finalize().map { String(format: "%02x", $0) }.joined()
}

/// The app's own runtime tree (D8): `stageCLI` installs the bundled CLI here as the `app` product,
/// root-owned and never on PATH, so the privileged helper — which runs standalone under launchd
/// after SMJobBless, no `Bundle.main` back to the .app — always resolves one fixed path. A CLI
/// install (`install.sh` → `/usr/local/ntfsmac`, or the Homebrew formula) is a separate product
/// the app never reads, stages over or removes.
public let installPrefix = "/Library/Application Support/com.khr898.ntfsmac/runtime"

/// Where app versions before D8 staged the CLI (shared with `install.sh`'s default). `stageCLI`
/// removes it on update only when it carries this helper's `cli-tree.sha256` marker — i.e. the
/// helper put it there — and nothing is mounted; an `install.sh` tree has no marker and stays.
public let legacyHelperStagedPrefix = "/usr/local/ntfsmac"

/// Where `stageCLI` copies the bundled `cli-src` before hashing and running it (issue #29).
/// Must sit under root-owned, non-group/other-writable ancestors: `/private/var` and
/// `/private/var/db` are `root:wheel 0755`. `/tmp` (sticky 1777) fails the root-path check
/// in `RealCommandRunner`, which is what left first-run setup spinning forever.
public let helperStagingRoot = "/private/var/db/com.khr898.ntfsmac"

/// Folders inside the runtime that no current code uses, removed on setup. `var` held
/// anylinuxfs state for the old root-owned drive listing; listing now uses the user's guest.
public let retiredRuntimeStatePaths = ["\(installPrefix)/var"]

/// Legacy constant kept for API compatibility.
/// Security review finding: the privileged helper runs as root and must NEVER resolve or execute
/// binaries from `/opt/homebrew`, because on Apple Silicon macOS, `/opt/homebrew` is owned by the
/// local user/admin group, allowing unprivileged local privilege escalation to root.
public let homebrewOptPrefix = "/opt/homebrew/opt/ntfsmac"

public let ntfsmacCandidatePrefixes = [installPrefix]

/// Privileged helper resolution: always returns `installPrefix` (the app's runtime tree).
/// Dropping Homebrew prefixes prevents local privilege escalation via user-writable directories.
public func resolveNtfsmacPrefix(fileManager: FileManager = .default) -> String {
    installPrefix
}

/// The app's per-user guest + settings folder (D8), the same one the staged runtime's
/// `runtime_alpine_profile_dir` picks for the `app` product. Never `~/.anylinuxfs` or `ntfsmac-cli`.
public func appProfileDirectory(home: URL) -> URL {
    home.appendingPathComponent("Library/Application Support/ntfsmac-app")
}

/// The app's per-user log folder (D8), matching `runtime_alpine_log_dir` for the `app` product.
public func appLogDirectory(home: URL) -> URL {
    home.appendingPathComponent("Library/Logs/ntfsmac-app")
}

/// Points every anylinuxfs the GUI runs as the user (`status`, `list`) at the app's own folders
/// (D8) through the inherited environment, so none of them falls back to `~/.anylinuxfs`.
public func exportAppProductDirectories(home: URL) {
    setenv("NTFSMAC_PRODUCT", "app", 1)
    setenv("NTFSMAC_PROFILE_DIR", appProfileDirectory(home: home).path, 1)
    setenv("NTFSMAC_LOG_DIR", appLogDirectory(home: home).path, 1)
}

public func resolveAnylinuxfsPath(fileManager: FileManager = .default) -> String {
    "\(installPrefix)/bin/anylinuxfs"
}

/// Verifies that an executable and every component of its path is owned by root (uid 0)
/// and not writable by group or others (st_mode & 0o022 == 0).
/// Prevents local privilege escalation where an attacker modifies an executable or replaces
/// a directory component to trick a root daemon into running malicious code.
/// No environment switch can disable this (audit F4): tests exercise `insecurePathComponent`
/// with their own `requiredOwner` instead.
public func isSecureRootOwnedExecutable(atPath path: String) -> Bool {
    insecurePathComponent(atPath: path) == nil
}

/// The first path (the executable itself, then each ancestor up to `/`) that fails the
/// `isSecureRootOwnedExecutable` rules, or `nil` when the whole chain is secure. Paths are
/// symlink-resolved first, so the returned component is the real one. `requiredOwner` is 0 in
/// production; tests pass their own uid to exercise the mode branch without being root.
public func insecurePathComponent(atPath path: String, requiredOwner: uid_t = 0) -> String? {
    let url = URL(fileURLWithPath: realPath(path))
    let resolvedPath = url.path

    var statBuf = stat()
    guard lstat(resolvedPath, &statBuf) == 0,
          (statBuf.st_mode & S_IFMT) == S_IFREG,
          (statBuf.st_mode & 0o111) != 0,
          statBuf.st_uid == requiredOwner,
          (statBuf.st_mode & 0o022) == 0
    else { return resolvedPath }

    var currentURL = url.deletingLastPathComponent()
    while currentURL.path != "/" {
        var dirStat = stat()
        guard lstat(currentURL.path, &dirStat) == 0,
              (dirStat.st_mode & S_IFMT) == S_IFDIR,
              dirStat.st_uid == requiredOwner,
              (dirStat.st_mode & 0o022) == 0
        else { return currentURL.path }
        currentURL = currentURL.deletingLastPathComponent()
    }

    // `/` itself is always root-owned; it must be root even when tests relax `requiredOwner`.
    var rootStat = stat()
    guard lstat("/", &rootStat) == 0, rootStat.st_uid == 0, (rootStat.st_mode & 0o022) == 0 else { return "/" }

    return nil
}

/// The kernel's canonical path (`realpath(3)`), or `path` unchanged when it can't be resolved
/// (it then fails the checks on its own). Not `URL.resolvingSymlinksInPath()`: that maps
/// "/private/var/..." back to "/var/...", which puts the `/var` symlink into the ancestor walk.
func realPath(_ path: String) -> String {
    guard let resolved = realpath(path, nil) else { return path }
    defer { free(resolved) }
    return String(cString: resolved)
}

/// A file macOS privacy protection (TCC) guards even from root: only a process with Full Disk
/// Access can open it. Raw disks (`/dev/rdisk*`) are not guarded, so they can't tell.
public let fullDiskAccessProbePath = "/Library/Application Support/com.apple.TCC/TCC.db"

/// Whether this process can open `path`. "Not permitted" means no Full Disk Access; a missing
/// file gives nothing to judge by, so it doesn't block the user.
public func fullDiskAccessGranted(probing path: String) -> Bool {
    let fd = Darwin.open(path, O_RDONLY)
    if fd >= 0 {
        Darwin.close(fd)
        return true
    }
    return errno != EPERM && errno != EACCES
}

/// Refusal text for `RealCommandRunner`: names the offending component so a user-owned
/// `/usr/local` (Intel-era Homebrew migration) or a `/tmp` staging path is diagnosable from the GUI.
func refusedExecutionMessage(for executablePath: String) -> String {
    let offending = insecurePathComponent(atPath: executablePath) ?? executablePath
    return "helper: refused execution of \(executablePath): \(offending) is not root-owned or is group/world-writable"
}

/// Recursively sets root:wheel ownership and strips group/other write permissions on a directory tree.
public func setSecureOwnershipRecursively(at directory: URL) {
    _ = chown(directory.path, 0, 0)
    _ = chmod(directory.path, 0o755)
    guard let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey]) else { return }
    for case let fileURL as URL in enumerator {
        _ = chown(fileURL.path, 0, 0)
        var st = stat()
        if lstat(fileURL.path, &st) == 0 {
            let mode = (st.st_mode & ~0o022)
            _ = chmod(fileURL.path, mode_t(mode))
        }
    }
}

public let helperMachServiceName = "com.khr898.ntfsmac.helper"

public enum FsDriver: String, Codable, Sendable {
    // Raw value matches `cli/commands/mount.sh`'s literal `--fs-driver` values (L1: ntfs-3g is
    // the implicit default, ntfs3 is opt-in only via this flag, never an `-o` token).
    case ntfs3g = "ntfs-3g"
    case ntfs3 = "ntfs3"
    // ext2/3/4: the kernel auto-detects, so this is NOT a --fs-driver value. It's the GUI's
    // signal to the helper to skip --fs-driver (ntfs-3g can't mount ext4) and pass
    // --ignore-permissions instead, so the NFS export gets all_squash,anonuid=0,anongid=0
    // (vendor vmproxy/main.rs:1327) and the macOS user can write past ext's Unix ownership.
    // Reuses the existing `driver` XPC channel — no protocol signature change. NTFS keeps
    // .ntfs3g/.ntfs3 and never gets all_squash ("do not change the NTFS part").
    case ext = "ext"
}

/// Generic passthrough result for wrapper scripts that only ever print human-readable text —
/// none of `mount.sh`/`unmount.sh`/`pf-anchor.sh`/`pf-teardown.sh` emit structured JSON, so this
/// carries the real (stdout+stderr, exit code) shape rather than inventing fields none of them
/// produce.
public struct CommandResult: Codable, Sendable {
    public var output: String
    public var exitCode: Int32

    public init(output: String, exitCode: Int32) {
        self.output = output
        self.exitCode = exitCode
    }
}

/// Mutating XPC surface. Mount/unmount call the CLI's per-session security transaction inside the
/// already-root helper; there is deliberately no raw "load these PF rules" method anymore. That
/// older split API could load an unevaluated anchor with no lifecycle ownership or measured state.
/// `listDrives`/`status`/`diagnose` are deliberately absent:
/// each is read-only and explicitly Don't-listed as privileged in their own units
/// (`3-drive-detect`, `3-status-speed`, `3-diagnose-ui` all call the CLI directly, unprivileged).
/// Every mutating method takes `authorization`: the external form of an Authorization Services
/// authorization holding that operation's right (`OperationAuthorization.swift`). It is checked,
/// and spent, before any input is acted on. Read-only methods (`version`, `listDrives`,
/// `securityStatus`, `checkFDA`) and `exitHelper` (self-exit only, refused while mounted) take none.
@objc public protocol HelperXPCProtocol {
    /// `device` is re-validated against `deviceNamePattern` inside the helper before any shell
    /// call — never trusts the caller (§3). `driver`'s raw value must match `FsDriver`.
    /// `readOnly`: appends `ro` to the NFS client mount options (`cli/lib/nfs-mount.sh`'s
    /// `--read-only` flag) — the only real lever for a requested read-only mount, since
    /// anylinuxfs/ntfs-3g have no mode-request flag of their own (confirmed: no `force`/mode
    /// field on `MountCmd` in the vendored `cli.rs`; ntfs-3g's own dirty-journal check is the
    /// only thing that can *also* force read-only, independent of this flag).
    func mount(device: String, driver: String, mountPoint: String?, readOnly: Bool, recoveryKey: String?, authorization: Data, reply: @escaping (Data?, String?) -> Void)

    /// `target` is re-validated against `isValidUnmountTarget` inside the helper.
    func unmount(target: String, authorization: Data, reply: @escaping (Data?, String?) -> Void)

    /// Quit with drives mounted: every target is validated before any runs, all are unmounted
    /// under one `.unmount` authorization (one password sheet), then stale sessions are
    /// reconciled. At most `maxUnmountAllTargets` targets.
    func unmountAll(targets: [String], authorization: Data, reply: @escaping (Data?, String?) -> Void)

    /// Removes one recorded session, or reconciles stale sessions when nil. Never flushes a
    /// global/shared anchor, so one mount cannot invalidate another mount's protection.
    func teardown(sessionID: String?, authorization: Data, reply: @escaping (Data?, String?) -> Void)

    /// Removes `installPrefix` (the app's runtime tree) plus the real invoking user's
    /// `~/Library/Application Support/ntfsmac-app` (guest + settings) and
    /// `~/Library/Logs/ntfsmac-app` — never a CLI install, and never the helper itself (see
    /// `uninstallHelper`). Rejects while any NFS mount is active, same safety check
    /// `uninstall.sh` makes.
    func removeDependencies(authorization: Data, reply: @escaping (Data?, String?) -> Void)

    /// Un-blesses this helper: deletes its own `/Library/LaunchDaemons` plist and
    /// `/Library/PrivilegedHelperTools` binary, replies to the client, then `launchctl bootout`s
    /// its own launchd job last. The last XPC call any client should make — the mach service is
    /// gone once this returns. Combined with `removeDependencies`, this is what lets "drag the
    /// app to Trash" leave zero leftovers.
    func uninstallHelper(authorization: Data, reply: @escaping (Data?, String?) -> Void)

    /// Runs the bundled `install.sh` (staged read-only inside the calling app's own
    /// `Contents/Resources/cli-src/`, `build/package-app.sh`) as this already-root helper
    /// process, as the `app` product into `installPrefix`, never linked onto the user's Terminal
    /// PATH (D8). `installScriptPath` is re-validated inside the helper (§3: never trust
    /// the caller) before any shell call — must resolve to a real file whose path literally
    /// ends `/Contents/Resources/cli-src/install.sh`, the one fixed layout this script ever
    /// produces; nothing else is accepted regardless of what the GUI sends.
    func stageCLI(installScriptPath: String, authorization: Data, reply: @escaping (Data?, String?) -> Void)

    /// Reports the CLI tree hash this specific running helper binary was built with
    /// (`expectedCLITreeHash`, same value `stageCLI` gates on). Has nothing to do with staging —
    /// it exists so `HelperInstaller` can tell "a helper is registered" (`SMJobCopyDictionary`,
    /// which only proves *some* job exists under the label — see its own doc comment) apart from
    /// "the registered helper is *this build's* helper." A daemon left running from a previous
    /// build reports its own old hash (or, for a helper old enough to predate this method
    /// entirely, doesn't answer at all) — both read as stale to the caller.
    func version(reply: @escaping (String?) -> Void)

    /// Runs `anylinuxfs list --microsoft` and `anylinuxfs list --linux` as root to enumerate all
    /// mountable NTFS, BitLocker, and ext partitions. Because the helper runs as root, unpartitioned
    /// whole-disk devices (e.g. BitLocker To Go USB drives on disk4) can be read with libblkid
    /// without the permission errors an unprivileged GUI process hits.
    func listDrives(reply: @escaping (Data?, String?) -> Void)

    /// Self-termination path for GUI Quit. The GUI's Quit flow first calls `unmount`/`teardown`
    /// for cleanup, then this so the privileged launchd on-demand helper doesn't linger as root
    /// after the app closes (Activity Monitor can't kill it without sudo — it must exit itself
    /// via XPC). Replies before `exit(0)`, same reason `uninstallHelper` does: a reply queued
    /// after self-termination never reaches the client, and the GUI's `await` would hang.
    /// Distinct from `uninstallHelper` (which un-blesses + bootouts the launchd job for removal);
    /// this leaves registration intact so the next app launch re-uses the same blessed helper.
    func exitHelper(reply: @escaping (Data?, String?) -> Void)

    /// Tests Full Disk Access (FDA) by attempting to open raw disk device /dev/rdisk0 read-only.
    func checkFDA(reply: @escaping (Bool) -> Void)

    /// Read-only: runs `libexec/ntfsmac/lib/security-status.sh <device>`, which re-verifies the
    /// root-only per-session state against live PF/route/mount state and prints only fixed
    /// security_* tokens. `device` is re-validated here. Mutates nothing.
    func securityStatus(device: String, reply: @escaping (Data?, String?) -> Void)
}

/// The pre-T12 unauthenticated uninstall selector (`uninstallHelperWithReply:`). Only the GUI uses
/// it, and only to clear a *stale* helper left by an older build before re-blessing; the current
/// helper does not export it, so it is not a way around authorization.
@objc public protocol LegacyHelperUninstallXPCProtocol {
    func uninstallHelper(reply: @escaping (Data?, String?) -> Void)
}

public let maxUnmountAllTargets = 64

/// The one place both ends build the XPC interface, so collection argument classes match.
public func makeHelperXPCInterface() -> NSXPCInterface {
    let interface = NSXPCInterface(with: HelperXPCProtocol.self)
    interface.setClasses(
        NSSet(array: [NSArray.self, NSString.self]) as! Set<AnyHashable>,
        for: #selector(HelperXPCProtocol.unmountAll(targets:authorization:reply:)),
        argumentIndex: 0,
        ofReply: false
    )
    return interface
}

/// Seam for `HelperService` so unit tests can assert on the exact argv built for a request
/// without ever spawning a real (privileged) process. `RealCommandRunner` is the only
/// production implementation.
public protocol PrivilegedCommandRunning {
    func run(_ executablePath: String, _ arguments: [String]) -> CommandResult
    func run(_ executablePath: String, _ arguments: [String], timeout: TimeInterval) -> CommandResult
    func runPipingStdin(_ input: String, to executablePath: String, _ arguments: [String]) -> CommandResult
}

extension PrivilegedCommandRunning {
    public func run(_ executablePath: String, _ arguments: [String], timeout: TimeInterval) -> CommandResult {
        run(executablePath, arguments)
    }
}

public struct RealCommandRunner: PrivilegedCommandRunning {
    public static let timeoutExitCode: Int32 = 124

    public init() {}

    private func buildEnvironment(for process: Process? = nil) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        if let connection = NSXPCConnection.current() {
            let uid = connection.effectiveUserIdentifier
            let gid = connection.effectiveGroupIdentifier
            env["SUDO_UID"] = String(uid)
            env["SUDO_GID"] = String(gid)
            if let pw = getpwuid(uid) {
                if let dir = pw.pointee.pw_dir {
                    env["HOME"] = String(cString: dir)
                }
                if let name = pw.pointee.pw_name {
                    let username = String(cString: name)
                    env["SUDO_USER"] = username
                    env["USER"] = username
                    env["LOGNAME"] = username
                }
            }
        }
        if let home = env["HOME"] {
            let prefFile = URL(fileURLWithPath: home).appendingPathComponent("Library/Preferences/com.khr898.ntfsmac.plist")
            if let dict = NSDictionary(contentsOf: prefFile),
               let preserve = dict["com.khr898.ntfsmac.settings.preservePrivateRelay"] as? Bool,
               preserve {
                env["NTFSMAC_PRESERVE_PRIVATE_RELAY"] = "1"
            }
        }
        process?.environment = env
        return env
    }

    private func configureEnvironment(for process: Process) {
        _ = buildEnvironment(for: process)
    }

    private func createSecureOutputFile() -> (url: URL, handle: FileHandle)? {
        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ntfsmac-command-\(UUID().uuidString)")
        let fd = open(outputURL.path, O_RDWR | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        return (outputURL, handle)
    }

    public func run(_ executablePath: String, _ arguments: [String]) -> CommandResult {
        if geteuid() == 0 && !isSecureRootOwnedExecutable(atPath: executablePath) {
            return CommandResult(output: refusedExecutionMessage(for: executablePath), exitCode: -1)
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        configureEnvironment(for: process)

        guard let (outputURL, outputHandle) = createSecureOutputFile() else {
            return CommandResult(output: "helper: failed to create command output file", exitCode: -1)
        }
        defer {
            try? outputHandle.close()
            try? FileManager.default.removeItem(at: outputURL)
        }
        process.standardOutput = outputHandle
        process.standardError = outputHandle

        do {
            try process.run()
        } catch {
            return CommandResult(output: "helper: failed to launch \(executablePath): \(error)", exitCode: -1)
        }

        process.waitUntilExit()
        try? outputHandle.synchronize()
        let output = (try? String(contentsOf: outputURL, encoding: .utf8)) ?? ""
        return CommandResult(output: output, exitCode: process.terminationStatus)
    }

    /// Runs an unprivileged or otherwise bounded command. The protocol requirement above stays
    /// unbounded because helper mount/install operations have their own lifecycle contracts; the
    /// GUI drive scanner opts into this overload so a wedged raw-device probe cannot live forever.
    /// A temporary file avoids pipe-buffer and inherited-pipe EOF traps if the child spawns its
    /// own short-lived probe subprocess before the timeout fires.
    public func run(
        _ executablePath: String,
        _ arguments: [String],
        timeout: TimeInterval
    ) -> CommandResult {
        if geteuid() == 0 && !isSecureRootOwnedExecutable(atPath: executablePath) {
            return CommandResult(output: refusedExecutionMessage(for: executablePath), exitCode: -1)
        }
        let env = buildEnvironment()

        guard let (outputURL, outputHandle) = createSecureOutputFile() else {
            return CommandResult(output: "helper: failed to create command output file", exitCode: -1)
        }
        defer {
            try? outputHandle.close()
            try? FileManager.default.removeItem(at: outputURL)
        }

        // Spawn in a dedicated process group (pgroup = 0 -> pgid == child pid) so a timeout
        // signals the entire command tree (e.g. ntfsmac -> unmount.sh -> anylinuxfs unmount)
        // rather than killing only the wrapper PID and stranding its descendants.
        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        let outFD = outputHandle.fileDescriptor
        posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&fileActions, outFD, STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, outFD, STDERR_FILENO)

        var spawnAttrs: posix_spawnattr_t?
        posix_spawnattr_init(&spawnAttrs)
        defer { posix_spawnattr_destroy(&spawnAttrs) }
        // Reset SIGTERM/SIGINT to default and unblock signals so children do not inherit
        // SIG_IGN from launchd/test harnesses and can shut down cleanly on timeout.
        var defaultSignals = sigset_t()
        sigemptyset(&defaultSignals)
        sigaddset(&defaultSignals, SIGTERM)
        sigaddset(&defaultSignals, SIGINT)
        posix_spawnattr_setsigdefault(&spawnAttrs, &defaultSignals)
        var emptyMask = sigset_t()
        sigemptyset(&emptyMask)
        posix_spawnattr_setsigmask(&spawnAttrs, &emptyMask)
        posix_spawnattr_setflags(
            &spawnAttrs,
            Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK)
        )
        posix_spawnattr_setpgroup(&spawnAttrs, 0)

        let argvStrings = [executablePath] + arguments
        var argv: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) } + [nil]
        defer { for ptr in argv { free(ptr) } }

        let envStrings = env.map { "\($0.key)=\($0.value)" }
        var envp: [UnsafeMutablePointer<CChar>?] = envStrings.map { strdup($0) } + [nil]
        defer { for ptr in envp { free(ptr) } }

        var childPID: pid_t = 0
        let spawnStatus = posix_spawn(
            &childPID,
            executablePath,
            &fileActions,
            &spawnAttrs,
            &argv,
            &envp
        )
        guard spawnStatus == 0 else {
            return CommandResult(
                output: "helper: failed to launch \(executablePath): \(String(cString: strerror(spawnStatus)))",
                exitCode: -1
            )
        }

        // Use waitid with WNOWAIT while polling so childPID is not reaped until after any
        // timeout group-kill completes — guaranteeing the kernel cannot reuse its PGID early.
        let timeoutNanoseconds = max(1_000_000, Int64(timeout * 1_000_000_000))
        let clockNow = { DispatchTime.now().uptimeNanoseconds }
        let deadline = clockNow() &+ UInt64(timeoutNanoseconds)
        var timedOut = false

        func childHasExited() -> Bool {
            var info = siginfo_t()
            while true {
                let rc = waitid(P_PID, id_t(childPID), &info, WEXITED | WNOHANG | WNOWAIT)
                if rc == 0 {
                    return info.si_pid != 0
                }
                if errno == EINTR { continue }
                return true
            }
        }

        while !childHasExited() {
            if clockNow() >= deadline {
                timedOut = true
                break
            }
            usleep(25_000)
        }

        if timedOut {
            // Give the child's own traps (e.g. run_with_progress _rwp_cleanup) a full grace
            // window to finish cleaning up descendants before escalating to SIGKILL on the group.
            _ = Darwin.kill(-childPID, SIGTERM)
            let graceDeadline = clockNow() &+ 1_000_000_000
            while !childHasExited() && clockNow() < graceDeadline {
                usleep(25_000)
            }
            _ = Darwin.kill(-childPID, SIGKILL)
        }

        var status: Int32 = 0
        while waitpid(childPID, &status, 0) < 0 && errno == EINTR {}
        let exitCode: Int32
        if (status & 0x7f) == 0 {
            exitCode = (status >> 8) & 0xff
        } else {
            exitCode = -(status & 0x7f)
        }

        try? outputHandle.synchronize()
        let output = (try? String(contentsOf: outputURL, encoding: .utf8)) ?? ""
        if timedOut {
            let suffix = output.isEmpty ? "" : "\n\(output)"
            return CommandResult(output: "command timed out\(suffix)", exitCode: Self.timeoutExitCode)
        }
        return CommandResult(output: output, exitCode: exitCode)
    }

    public func runPipingStdin(_ input: String, to executablePath: String, _ arguments: [String]) -> CommandResult {
        if geteuid() == 0 && !isSecureRootOwnedExecutable(atPath: executablePath) {
            return CommandResult(output: refusedExecutionMessage(for: executablePath), exitCode: -1)
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        configureEnvironment(for: process)

        guard let (outputURL, outputHandle) = createSecureOutputFile() else {
            return CommandResult(output: "helper: failed to create command output file", exitCode: -1)
        }
        defer {
            try? outputHandle.close()
            try? FileManager.default.removeItem(at: outputURL)
        }

        let inPipe = Pipe()
        process.standardInput = inPipe
        process.standardOutput = outputHandle
        process.standardError = outputHandle

        do {
            try process.run()
        } catch {
            return CommandResult(output: "helper: failed to launch \(executablePath): \(error)", exitCode: -1)
        }
        do {
            try inPipe.fileHandleForWriting.write(contentsOf: input.data(using: .utf8) ?? Data())
        } catch {
            // EPIPE or child closed pipe early
        }
        try? inPipe.fileHandleForWriting.close()
        process.waitUntilExit()
        try? outputHandle.synchronize()
        let output = (try? String(contentsOf: outputURL, encoding: .utf8)) ?? ""
        return CommandResult(output: output, exitCode: process.terminationStatus)
    }
}

/// Implements the minimal privileged XPC surface (§3, `3-xpc-helper`'s Do clause). Every method
/// re-validates its own input before `runner` ever sees it — the helper
/// treats every caller as hostile regardless of what the GUI/CLI already checked.
public final class HelperService: NSObject, HelperXPCProtocol {
    /// One lock across every connection-owned HelperService instance. Mutating calls must not
    /// interleave a mount with teardown/staging/removal: that could erase a freshly created
    /// session anchor or delete the CLI while a privileged operation is starting.
    private static let mutationLock = NSLock()
    private let runner: PrivilegedCommandRunning
    private let resolvePrefix: @Sendable () -> String
    private let expectedCLITreeHash: String
    private let exitSink: @Sendable () -> Void
    private let fdaCheck: (@Sendable () -> Bool)?
    private let stagingRoot: String
    private let legacyStagedPrefix: String
    private let retiredRuntimePaths: [String]
    private let authorizer: AuthorizationVerifying
    private let replayGuard: AuthorizationReplayGuard
    private let rightsRemover: @Sendable () -> Void

    /// `ntfsmacPrefix`, when passed (tests only), pins the CLI location instead of resolving it
    /// live. Production always passes `nil` so every privileged call below re-runs
    /// `resolveNtfsmacPrefix()` fresh rather than freezing a snapshot at `HelperService.init`.
    /// That distinction matters because `main.swift` creates one `HelperService` per XPC
    /// connection, and the GUI opens several independent connections at launch
    /// (`MountController`, `RemountController`, `CLIAutoStager`, `HelperInstaller`,
    /// `HelperUninstaller` each default-construct their own `HelperClient()`) — often before
    /// first-run CLI staging (`stageCLI`) has finished writing the binary, or before a later
    /// brew relink/reinstall changes which candidate prefix is live. A snapshot taken at that
    /// early moment stayed wrong for the connection's entire lifetime with no way to recover
    /// short of relaunching the GUI. Re-resolving is two cheap `isExecutableFile` stats — worth
    /// paying on every call to never go stale. `expectedCLITreeHash` defaults to the
    /// build-time-generated manifest so production always checks against what actually shipped
    /// with this binary; tests inject their own known-good hash instead of depending on a real
    /// build having run. `stagingRoot` is injectable for tests only (never read from the
    /// environment); production always uses `helperStagingRoot`.
    /// `authorizer`/`replayGuard`/`rightsRemover` default to the real Authorization Services
    /// pieces; tests inject fakes (and a private replay guard per service).
    public init(
        authorizer: AuthorizationVerifying = SystemAuthorizationVerifier(),
        replayGuard: AuthorizationReplayGuard = .shared,
        rightsRemover: @Sendable @escaping () -> Void = { OperationRights.removeAll() },
        runner: PrivilegedCommandRunning,
        ntfsmacPrefix: String? = nil,
        expectedCLITreeHash: String = GeneratedCLIManifest.expectedTreeHashHex,
        exitSink: @Sendable @escaping () -> Void = { exit(0) },
        fdaCheck: (@Sendable () -> Bool)? = nil,
        stagingRoot: String = helperStagingRoot,
        legacyStagedPrefix: String = legacyHelperStagedPrefix,
        retiredRuntimePaths: [String] = retiredRuntimeStatePaths
    ) {
        self.runner = runner
        if let ntfsmacPrefix {
            self.resolvePrefix = { ntfsmacPrefix }
        } else {
            self.resolvePrefix = { resolveNtfsmacPrefix() }
        }
        self.expectedCLITreeHash = expectedCLITreeHash
        self.exitSink = exitSink
        self.fdaCheck = fdaCheck
        self.stagingRoot = stagingRoot
        self.legacyStagedPrefix = legacyStagedPrefix
        self.retiredRuntimePaths = retiredRuntimePaths
        self.authorizer = authorizer
        self.replayGuard = replayGuard
        self.rightsRemover = rightsRemover
    }

    /// Spends `authorization` for `operation`; on failure replies with a rejection. Runs before any
    /// input is used, so an unauthorized caller learns nothing beyond "not authorized".
    private func authorize(_ operation: PrivilegedOperation, _ authorization: Data, reply: (Data?, String?) -> Void) -> Bool {
        guard replayGuard.claim(externalForm: authorization, operation: operation),
              authorizer.verify(operation, externalForm: authorization)
        else {
            reply(nil, "rejected: not authorized for \(operation.rawValue)")
            return false
        }
        return true
    }

    private func encode(_ result: CommandResult, reply: (Data?, String?) -> Void) {
        guard let data = try? JSONEncoder().encode(result) else {
            reply(nil, "helper: failed to encode result")
            return
        }
        reply(data, nil)
    }

    public func mount(device: String, driver: String, mountPoint: String?, readOnly: Bool, recoveryKey: String?, authorization: Data, reply: @escaping (Data?, String?) -> Void) {
        guard authorize(.mount, authorization, reply: reply) else { return }
        Self.mutationLock.lock()
        defer { Self.mutationLock.unlock() }
        guard validateDevice(device) else {
            reply(nil, "rejected: device \"\(device)\" does not match \(deviceNamePattern)")
            return
        }
        guard let fsDriver = FsDriver(rawValue: driver) else {
            reply(nil, "rejected: unknown driver \"\(driver)\"")
            return
        }
        if let mountPoint, !isValidMountPoint(mountPoint) {
            reply(nil, "rejected: mountPoint \"\(mountPoint)\" is not a valid /Volumes/ path")
            return
        }
        if let recoveryKey, recoveryKey.isEmpty || recoveryKey.utf8.count > 256 || recoveryKey.contains("\n") || recoveryKey.contains("\r") {
            reply(nil, "rejected: invalid BitLocker password or recovery key")
            return
        }
        var args = [device]
        if let mountPoint { args.append(mountPoint) }
        if fsDriver == .ext {
            // ext: no --fs-driver (kernel auto-detects; ntfs-3g can't mount ext4) + all_squash
            // so the macOS user can write past ext's Unix ownership. NTFS keeps --fs-driver.
            args.append("--ignore-permissions")
        } else {
            args.append(contentsOf: ["--fs-driver", fsDriver.rawValue])
        }
        if readOnly { args.append("--read-only") }
        let executable = "\(resolvePrefix())/bin/ntfsmac"
        let result: CommandResult
        if let recoveryKey {
            args.append("--bitlocker-credential-stdin")
            result = runner.runPipingStdin(recoveryKey + "\n", to: executable, ["mount"] + args)
        } else {
            args.append("--credential-required-error")
            result = runner.run(executable, ["mount"] + args)
        }
        encode(result, reply: reply)
    }

    public func unmount(target: String, authorization: Data, reply: @escaping (Data?, String?) -> Void) {
        guard authorize(.unmount, authorization, reply: reply) else { return }
        Self.mutationLock.lock()
        defer { Self.mutationLock.unlock() }
        guard isValidUnmountTarget(target) else {
            reply(nil, "rejected: unmount target \"\(target)\" is neither a valid device nor a /Volumes/ path")
            return
        }
        let result = runner.run("\(resolvePrefix())/bin/ntfsmac", ["unmount", target], timeout: Self.unmountTimeout)
        encode(result, reply: reply)
    }

    /// Exceeds `cli/commands/unmount.sh`'s own bounded budget (60s unmount + status/wait/stop
    /// grace) so the CLI finishes clean teardown instead of being SIGKILL'd mid-cleanup at 30s.
    static let unmountTimeout: TimeInterval = 90.0

    public func unmountAll(targets: [String], authorization: Data, reply: @escaping (Data?, String?) -> Void) {
        guard authorize(.unmount, authorization, reply: reply) else { return }
        Self.mutationLock.lock()
        defer { Self.mutationLock.unlock() }
        guard !targets.isEmpty, targets.count <= maxUnmountAllTargets else {
            reply(nil, "rejected: unmountAll needs 1...\(maxUnmountAllTargets) targets")
            return
        }
        if let bad = targets.first(where: { !isValidUnmountTarget($0) }) {
            reply(nil, "rejected: unmount target \"\(bad)\" is neither a valid device nor a /Volumes/ path")
            return
        }
        let prefix = resolvePrefix()
        var outputs: [String] = []
        var firstFailure: Int32 = 0
        for target in targets {
            let result = runner.run("\(prefix)/bin/ntfsmac", ["unmount", target], timeout: Self.unmountTimeout)
            if !result.output.isEmpty { outputs.append(result.output) }
            if result.exitCode != 0 && firstFailure == 0 { firstFailure = result.exitCode }
        }
        // Same reconcile the GUI's Quit used to request separately; covered by this one approval.
        let reconcile = runner.run("\(prefix)/libexec/ntfsmac/lib/pf-teardown.sh", [], timeout: 30.0)
        if !reconcile.output.isEmpty { outputs.append(reconcile.output) }
        encode(CommandResult(output: outputs.joined(separator: "\n"), exitCode: firstFailure), reply: reply)
    }

    public func teardown(sessionID: String?, authorization: Data, reply: @escaping (Data?, String?) -> Void) {
        guard authorize(.teardown, authorization, reply: reply) else { return }
        Self.mutationLock.lock()
        defer { Self.mutationLock.unlock() }
        if let sessionID, !validateDevice(sessionID) {
            reply(nil, "rejected: sessionID \"\(sessionID)\" does not match \(deviceNamePattern)")
            return
        }
        var args: [String] = []
        if let sessionID { args.append(sessionID) }
        let result = runner.run("\(resolvePrefix())/libexec/ntfsmac/lib/pf-teardown.sh", args, timeout: 30.0)
        encode(result, reply: reply)
    }

    public func removeDependencies(authorization: Data, reply: @escaping (Data?, String?) -> Void) {
        guard authorize(.remove, authorization, reply: reply) else { return }
        Self.mutationLock.lock()
        defer { Self.mutationLock.unlock() }
        guard noActiveNfsMount() else {
            reply(nil, "rejected: an NFS mount is currently active — unmount it first")
            return
        }

        // Resolved once and reused for the rest of this call — every path below must agree on
        // the same prefix within one invocation (reporting one path in `removedPaths` while
        // deleting another would be its own bug), unlike `mount`/`unmount` which only ever touch
        // the prefix once each.
        let prefix = resolvePrefix()
        // Reconcile rather than flushing every record. If another non-XPC CLI mount appears,
        // active state is preserved and the second mount-table check below aborts removal.
        let cleanup = runner.run("\(prefix)/libexec/ntfsmac/lib/pf-teardown.sh", [], timeout: 30.0)
        guard cleanup.exitCode == 0,
              !cleanup.output.contains("=unknown"),
              !cleanup.output.contains("=notEnforced")
        else {
            reply(nil, "rejected: session security cleanup could not be proven")
            return
        }

        // Re-check immediately before the destructive delete, not just once at the top — a
        // concurrent `mount(...)` XPC call could land in the gap between the first check and
        // here (a fresh `HelperService` per connection, no shared lock). Narrows, doesn't
        // eliminate, the TOCTOU window; this project's own priority ordering ("security and
        // connection stability outrank speed") calls for the extra check over skipping it.
        guard noActiveNfsMount() else {
            reply(nil, "rejected: an NFS mount became active — aborting before removing files")
            return
        }

        var removedPaths = [prefix]
        _ = runner.run("/bin/rm", ["-rf", prefix])
        // The app's own runtime sits in a com.khr898.ntfsmac folder of its own; rmdir removes it
        // only if nothing else is in it. Any other prefix's parent is never touched.
        if prefix == installPrefix {
            _ = runner.run("/bin/rmdir", [(prefix as NSString).deletingLastPathComponent])
        }
        // The helper's setup working folder (stageCLI), only ever ntfsmac's own.
        _ = runner.run("/bin/rm", ["-rf", stagingRoot])
        removedPaths.append(stagingRoot)

        if let home = Self.invokingUserHomeDirectory() {
            let statePaths = Self.appUserStatePaths(home: home)
            removedPaths.append(contentsOf: statePaths)
            _ = runner.run("/bin/rm", ["-rf"] + statePaths)
        }

        encode(CommandResult(output: removedPaths.joined(separator: "\n"), exitCode: 0), reply: reply)
    }

    /// The app's own per-user folders (D8): guest + settings, and logs. Never `~/.anylinuxfs` or
    /// the CLI's `ntfsmac-cli` folders — those belong to a different product.
    public static func appUserStatePaths(home: URL) -> [String] {
        [appProfileDirectory(home: home).path, appLogDirectory(home: home).path]
    }

    private func noActiveNfsMount() -> Bool {
        runner.run("/sbin/mount", ["-t", "nfs"]).output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public func stageCLI(installScriptPath: String, authorization: Data, reply: @escaping (Data?, String?) -> Void) {
        guard authorize(.install, authorization, reply: reply) else { return }
        Self.mutationLock.lock()
        defer { Self.mutationLock.unlock() }
        guard isValidStageCLIPath(installScriptPath) else {
            reply(nil, "rejected: installScriptPath \"\(installScriptPath)\" is not a bundled install.sh")
            return
        }
        // Resolve symlinks before either check below — a component could be swapped between an
        // earlier look and this one otherwise (the same TOCTOU class `removeDependencies`'
        // immediate-recheck-before-delete already guards against elsewhere in this file).
        let resolvedScriptPath = URL(fileURLWithPath: realPath(installScriptPath))
        guard FileManager.default.isExecutableFile(atPath: resolvedScriptPath.path) else {
            reply(nil, "rejected: \(installScriptPath) does not exist or isn't executable")
            return
        }
        let cliSrcDir = resolvedScriptPath.deletingLastPathComponent()

        // TOCTOU mitigation: stage cli-src into a secure 0700 root:wheel directory before hashing
        // and executing, preventing unprivileged users from swapping files mid-flight. The parent
        // is `stagingRoot` (not /tmp, issue #29) so every ancestor passes the runner's root-path check.
        guard prepareStagingRoot() else {
            reply(nil, "rejected: staging root \(stagingRoot) is not a secure root-owned directory")
            return
        }
        let secureStagingDir = URL(fileURLWithPath: stagingRoot).appendingPathComponent("stage-\(UUID().uuidString)")
        guard mkdir(secureStagingDir.path, 0o700) == 0 else {
            reply(nil, "rejected: failed to create secure staging directory: \(String(cString: strerror(errno)))")
            return
        }
        if geteuid() == 0 {
            _ = chown(secureStagingDir.path, 0, 0)
            _ = chmod(secureStagingDir.path, 0o700)
        }
        defer {
            try? FileManager.default.removeItem(at: secureStagingDir)
        }

        let stagedCliSrcDir = secureStagingDir.appendingPathComponent("cli-src")
        do {
            try FileManager.default.copyItem(at: cliSrcDir, to: stagedCliSrcDir)
            if geteuid() == 0 {
                setSecureOwnershipRecursively(at: stagedCliSrcDir)
            }
        } catch {
            reply(nil, "rejected: failed to copy cli-src to secure staging directory: \(error)")
            return
        }

        guard let actualHash = computeTreeHash(at: stagedCliSrcDir), actualHash == expectedCLITreeHash else {
            reply(nil, "rejected: cli-src content does not match the hash pinned into this helper at build time — refusing (possible tampering)")
            return
        }
        removeLegacyHelperStagedCLI()
        for path in retiredRuntimePaths {
            try? FileManager.default.removeItem(atPath: path)
        }
        // Idempotency: if the installed CLI tree already matches this helper's pinned hash, skip
        // the reinstall. Without this, a new app build re-blesses the helper but `CLIAutoStager`
        // never re-stages (it skips on "any ntfsmac installed"), so the installed `ntfsmac` stays
        // stale and rejects flags the new helper sends (e.g. --ignore-permissions). The marker is
        // written by this helper after a successful install, so a mismatch/missing marker means
        // "stale or first run" → run install.sh, then refresh the marker.
        let markerPath = "\(installPrefix)/libexec/ntfsmac/cli-tree.sha256"
        if let marker = try? String(contentsOfFile: markerPath, encoding: .utf8),
           marker.trimmingCharacters(in: .whitespacesAndNewlines) == expectedCLITreeHash {
            encode(CommandResult(output: "cli already current", exitCode: 0), reply: reply)
            return
        }
        let stagedScriptPath = stagedCliSrcDir.appendingPathComponent("install.sh")
        let result = runner.run(stagedScriptPath.path, ["--no-path-link", "--product", "app", "--prefix", installPrefix])
        if result.exitCode == 0 {
            try? expectedCLITreeHash.write(toFile: markerPath, atomically: true, encoding: .utf8)
        }
        encode(result, reply: reply)
    }

    /// D10: an app update never leaves the CLI tree an older app version staged behind. Only a
    /// tree carrying this helper's marker is removed, and never while anything is mounted.
    private func removeLegacyHelperStagedCLI() {
        let marker = "\(legacyStagedPrefix)/libexec/ntfsmac/cli-tree.sha256"
        guard FileManager.default.fileExists(atPath: marker), noActiveNfsMount() else { return }
        _ = runner.run("/bin/rm", ["-rf", legacyStagedPrefix])
    }

    /// Creates `stagingRoot` (0700, root:wheel when root) if missing, then verifies it is a real
    /// directory (not a symlink) that isn't group/world-writable and, when running as root, is
    /// root-owned. Also removes `stage-*` leftovers from a helper that crashed mid-stage — only
    /// direct children with that prefix, nothing else in the root is touched.
    private func prepareStagingRoot() -> Bool {
        if mkdir(stagingRoot, 0o700) == 0, geteuid() == 0 {
            _ = chown(stagingRoot, 0, 0)
            _ = chmod(stagingRoot, 0o700)
        }
        var st = stat()
        guard lstat(stagingRoot, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR,
              (st.st_mode & 0o022) == 0,
              geteuid() != 0 || st.st_uid == 0
        else { return false }

        let entries = (try? FileManager.default.contentsOfDirectory(atPath: stagingRoot)) ?? []
        for name in entries where name.hasPrefix("stage-") {
            try? FileManager.default.removeItem(atPath: (stagingRoot as NSString).appendingPathComponent(name))
        }
        return true
    }

    public func version(reply: @escaping (String?) -> Void) {
        reply(expectedCLITreeHash)
    }

    public func listDrives(reply: @escaping (Data?, String?) -> Void) {
        Self.mutationLock.lock()
        defer { Self.mutationLock.unlock() }
        // Lists through the guest a GUI mount uses (the user's ntfsmac-app folder), prepared from
        // the bundled guest first when needed. A root-owned state folder can't work: anylinuxfs
        // sets its guest up as the user, which failed with "permission denied" and listed nothing.
        let script = "\(resolvePrefix())/libexec/ntfsmac/lib/list-for-app.sh"
        guard FileManager.default.isExecutableFile(atPath: script) else {
            reply(nil, "rejected: drive listing script not found or not executable at \(script)")
            return
        }
        // The runner itself refuses a script whose path isn't root-owned and locked down.
        // Preparing the guest (it may unpack the bundled one, a few seconds) is its own step, so
        // each listing gets a short limit. A step that times out is retried once: the first run
        // after a fresh install was seen to stall (a listing inside anylinuxfs; the setup after the
        // guest had unpacked), and the retry is quick.
        func retriedOnTimeout(_ argument: String, timeout: TimeInterval) -> CommandResult {
            let first = runner.run(script, [argument], timeout: timeout)
            guard first.exitCode == RealCommandRunner.timeoutExitCode else { return first }
            return runner.run(script, [argument], timeout: timeout)
        }
        let prepare = retriedOnTimeout("--prepare", timeout: 90.0)
        guard prepare.exitCode == 0 else {
            encode(prepare, reply: reply)
            return
        }
        let microsoft = retriedOnTimeout("--microsoft", timeout: 20.0)
        // Linux drives can need the guest VM started to be identified, so they get longer.
        let linux = retriedOnTimeout("--linux", timeout: 45.0)
        let exitCode: Int32
        let combinedOutput: String
        if microsoft.exitCode == 0 || linux.exitCode == 0 {
            exitCode = 0
            var outputs: [String] = []
            if !microsoft.output.isEmpty { outputs.append(microsoft.output) }
            if !linux.output.isEmpty { outputs.append(linux.output) }
            combinedOutput = outputs.joined(separator: "\n")
        } else {
            exitCode = microsoft.exitCode != 0 ? microsoft.exitCode : linux.exitCode
            combinedOutput = [microsoft.output, linux.output].filter { !$0.isEmpty }.joined(separator: "\n")
        }
        encode(CommandResult(output: combinedOutput, exitCode: exitCode), reply: reply)
    }

    /// Deliberately does not take `mutationLock`: the status script only reads state and live
    /// PF/route/mount tables, and the GUI polls it while the popover is open. Holding the lock
    /// would queue every refresh behind a mount that can take a minute. A status read racing a
    /// mount just sees the pre- or post-mount state; the next refresh corrects it.
    public func securityStatus(device: String, reply: @escaping (Data?, String?) -> Void) {
        guard validateDevice(device) else {
            reply(nil, "rejected: device \"\(device)\" does not match \(deviceNamePattern)")
            return
        }
        let result = runner.run("\(resolvePrefix())/libexec/ntfsmac/lib/security-status.sh", [device], timeout: 10.0)
        encode(result, reply: reply)
    }

    public func checkFDA(reply: @escaping (Bool) -> Void) {
        if let check = fdaCheck {
            reply(check())
            return
        }
        reply(fullDiskAccessGranted(probing: fullDiskAccessProbePath))
    }

    public func uninstallHelper(authorization: Data, reply: @escaping (Data?, String?) -> Void) {
        guard authorize(.uninstall, authorization, reply: reply) else { return }
        Self.mutationLock.lock()
        defer { Self.mutationLock.unlock() }
        let label = helperMachServiceName
        rightsRemover()
        _ = runner.run("/bin/rm", ["-f", "/Library/LaunchDaemons/\(label).plist"])
        // Deleting our own running binary is safe on Unix — the inode stays valid until this
        // process exits.
        let removeBinary = runner.run("/bin/rm", ["-f", "/Library/PrivilegedHelperTools/\(label)"])
        _ = runner.run("/usr/bin/tccutil", ["reset", "SystemPolicyAllFiles", label])
        _ = runner.run("/usr/bin/tccutil", ["reset", "All", label])
        _ = runner.run("/bin/launchctl", ["enable", "system/\(label)"])
        encode(removeBinary, reply: reply)
        // `bootout` sends this very process a kill signal and (per its documented semantics)
        // can finish tearing the process down before a reply queued *after* it would ever reach
        // the client — confirmed live as the actual cause of "can't communicate with helper" on
        // every uninstall attempt on a real second Mac (this bug reproduces independent of the
        // app's install path or quarantine state; it's a self-inflicted race, not either of
        // those). Replying first, then self-terminating last, is the fix: nothing after this
        // point should assume the helper is still reachable.
        _ = runner.run("/bin/launchctl", ["bootout", "system/\(label)"])
    }

    public func exitHelper(reply: @escaping (Data?, String?) -> Void) {
        Self.mutationLock.lock()
        defer { Self.mutationLock.unlock() }
        guard noActiveNfsMount() else {
            reply(nil, "rejected: cannot exit helper while NFS mounts are active")
            return
        }
        // Reply first, then self-terminate — same ordering as `uninstallHelper`: a reply queued
        // after `exit(0)` never reaches the client and the GUI's `await` hangs. `exitSink`
        // defaults to `exit(0)` in production; tests inject a capturing closure so they can
        // assert the call happened without terminating the test process.
        reply(Data(), nil)
        exitSink()
    }

    /// The GUI runs unprivileged as the real logged-in user; this helper runs as root under
    /// launchd, so `NSHomeDirectory()`/`$HOME` here would resolve to *root's* home, not the
    /// user's. `NSXPCConnection.current()` returns the connection driving the call presently in
    /// flight (Apple's documented pattern for this), and `effectiveUserIdentifier` is a
    /// kernel-verified peer credential — not client-supplied data, so it can't be spoofed by a
    /// malicious message the way a plain parameter could. Mirrors anylinuxfs's own
    /// `home_dir_from_uid` (`vendor/.../anylinuxfs/src/main.rs`) — same problem, same class of
    /// solution.
    private static func invokingUserHomeDirectory() -> URL? {
        guard let uid = NSXPCConnection.current()?.effectiveUserIdentifier,
              let pw = getpwuid(uid), let dir = pw.pointee.pw_dir
        else { return nil }
        return URL(fileURLWithPath: String(cString: dir))
    }
}

extension NSXPCConnection {
    public var connectionAuditToken: audit_token_t? {
        guard let value = self.value(forKey: "auditToken") as? NSValue else { return nil }
        var token = audit_token_t()
        value.getValue(&token)
        return token
    }
}

/// What the helper learns about a connecting process's code from its kernel audit token.
/// `signatureValid` means: the running code satisfies `identifier "<expected>"`, and its on-disk
/// bundle passes strict, all-architecture, nested-code signature validation.
public struct ClientCodeInfo: Equatable, Sendable {
    public let signatureValid: Bool
    public let mainExecutable: URL?

    public init(signatureValid: Bool, mainExecutable: URL?) {
        self.signatureValid = signatureValid
        self.mainExecutable = mainExecutable
    }
}

/// Injected so the caller policy can be tested without real signed bundles.
public protocol ClientCodeInspecting: Sendable {
    func inspect(auditToken: audit_token_t, expectedIdentifier: String) -> ClientCodeInfo?
}

/// Where a client app's embedded copy of the helper lives, given the client's main executable:
/// `<X>.app/Contents/MacOS/<exe>` → `<X>.app/Contents/Library/LaunchServices/<label>`.
/// Anything that isn't a bundle executable at exactly that position returns nil.
public func embeddedHelperURL(forClientExecutable executable: URL, helperLabel: String) -> URL? {
    let macOS = executable.deletingLastPathComponent()
    let contents = macOS.deletingLastPathComponent()
    let app = contents.deletingLastPathComponent()
    guard !executable.lastPathComponent.isEmpty,
          macOS.lastPathComponent == "MacOS",
          contents.lastPathComponent == "Contents",
          app.pathExtension == "app"
    else { return nil }
    return contents.appendingPathComponent("Library/LaunchServices/\(helperLabel)")
}

/// SHA-256 of a regular file. Symlinks, directories and unreadable files give nil.
public func sha256OfRegularFile(_ url: URL) -> Data? {
    guard let type = try? FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType,
          type == .typeRegular,
          let data = try? Data(contentsOf: url)
    else { return nil }
    return Data(SHA256.hash(data: data))
}

/// Who may connect to the helper at all (before T12a's per-action authorization applies).
///
/// Accepts a caller only when:
/// 1. it has a kernel audit token (no pid fallback — pids can be recycled);
/// 2. its running code satisfies `identifier "com.khr898.ntfsmac"` and its bundle passes strict,
///    nested-code signature validation;
/// 3. it is a `.app` bundle executable whose embedded `Contents/Library/LaunchServices/<helper>`
///    is byte-identical (SHA-256) to the helper binary that is running now.
///
/// Honest limits: signing is ad-hoc (no paid Apple Developer account), so there is no trusted
/// certificate to pin. Anyone can copy ntfsmac.app, change it, keep the original helper inside
/// and re-sign the copy, and they will pass this check. It only ties callers to bundles that ship
/// *this* helper build; it is not what keeps unprivileged code from acting as root. That is the
/// per-action administrator authorization every mutating call must carry (`OperationAuthorization`).
/// With a Developer ID this would become a team-ID requirement instead.
public struct ClientCallerPolicy: Sendable {
    public let expectedIdentifier: String
    public let helperLabel: String
    /// SHA-256 of the running helper binary; nil means it couldn't be read, so every caller is refused.
    public let runningHelperDigest: Data?
    let inspector: any ClientCodeInspecting
    let digestOfFile: @Sendable (URL) -> Data?

    public init(expectedIdentifier: String,
                helperLabel: String,
                runningHelperDigest: Data?,
                inspector: any ClientCodeInspecting = SystemClientCodeInspector(),
                digestOfFile: @escaping @Sendable (URL) -> Data? = sha256OfRegularFile) {
        self.expectedIdentifier = expectedIdentifier
        self.helperLabel = helperLabel
        self.runningHelperDigest = runningHelperDigest
        self.inspector = inspector
        self.digestOfFile = digestOfFile
    }

    public func accepts(auditToken: audit_token_t?) -> Bool {
        guard let auditToken, let runningHelperDigest,
              let info = inspector.inspect(auditToken: auditToken, expectedIdentifier: expectedIdentifier),
              info.signatureValid,
              let executable = info.mainExecutable,
              let embedded = embeddedHelperURL(forClientExecutable: executable, helperLabel: helperLabel),
              let embeddedDigest = digestOfFile(embedded)
        else { return false }
        return embeddedDigest == runningHelperDigest
    }

    public func accepts(connection: NSXPCConnection) -> Bool {
        accepts(auditToken: connection.connectionAuditToken)
    }
}

public struct SystemClientCodeInspector: ClientCodeInspecting {
    public init() {}

    public func inspect(auditToken: audit_token_t, expectedIdentifier: String) -> ClientCodeInfo? {
        var token = auditToken
        let tokenData = Data(bytes: &token, count: MemoryLayout<audit_token_t>.size)
        let attributes = [kSecGuestAttributeAudit: tokenData] as CFDictionary
        var code: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess, let code else {
            return nil
        }
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString("identifier \"\(expectedIdentifier)\"" as CFString, [],
                                             &requirement) == errSecSuccess,
              let requirement else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }

        let strict = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode)
        let valid = SecCodeCheckValidity(code, [], requirement) == errSecSuccess
            && SecStaticCodeCheckValidity(staticCode, strict, requirement) == errSecSuccess

        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, [], &info) == errSecSuccess,
              let dict = info as? [String: Any] else {
            return ClientCodeInfo(signatureValid: false, mainExecutable: nil)
        }
        let executable = dict[kSecCodeInfoMainExecutable as String] as? URL
        return ClientCodeInfo(signatureValid: valid, mainExecutable: executable)
    }
}
