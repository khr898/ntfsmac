import Foundation
import HelperShared
import os

/// One partition `anylinuxfs list` reports as mountable by ntfsmac: NTFS/BitLocker
/// (the existing Windows set) or ext2/3/4. GUI-PLAN.md "Auto-detect compatible drives" —
/// read-only, no privileged call (this unit's Don't clause: listing never goes through the
/// XPC helper).
public struct Drive: Identifiable, Equatable, Sendable {
    /// `diskNsM`, already re-checked against `deviceNamePattern` (L6) at parse time.
    public let identifier: String
    /// Raw fstype anylinuxfs emits: "ntfs" | "BitLocker" (WINDOWS_FS_TYPES) or
    /// "ext" (GPT-name fallback) or "ext2" | "ext3" | "ext4" (blkid fs_type). See `allowedFsTypes` below.
    public let fsType: String
    /// Volume label; empty when the partition has none.
    public let label: String
    /// Already human-formatted by anylinuxfs, e.g. "500.0 GB" — not re-parsed to bytes.
    public let size: String

    public var id: String { identifier }

    public init(identifier: String, fsType: String, label: String, size: String) {
        self.identifier = identifier
        self.fsType = fsType
        self.label = label
        self.size = size
    }
}

/// Parses `anylinuxfs list` text into `Drive` models. There is no `--json` flag on `ListCmd`
/// (confirmed in `cli.rs`, same finding `3-xpc-helper` made for mount/unmount) — the real output
/// is `diskutil list`, augmented in place: `darwin::augment_line` substitutes the TYPE column
/// with the real fs_type and the NAME column with the volume label at fixed widths
/// (`vendor/src/anylinuxfs/anylinuxfs/src/diskutil/{mod,darwin}.rs`). Whole-disk partition
/// scheme headers (e.g. "GUID_partition_scheme" on index 0) and the header line are
/// naturally excluded by `allowedFsTypes`. Unpartitioned whole-disk drives (e.g. BitLocker To Go
/// or superfloppy volumes) surface on row 0 with an allowed fsType and are parsed as valid drives.
///
/// The TYPE column is NOT always a single blkid fstype token: for NTFS, blkid's fs_type can be
/// empty, so `augment_line` falls back to the raw partition type. GPT then reports "Microsoft
/// Basic Data", while MBR reports "Windows_NTFS". The regex captures the TYPE+NAME columns as
/// one blob and `deriveFsTypeAndLabel` maps both prefixes to ntfs. Both names are part of the
/// server's WINDOWS_FS_TYPES set. The fstype is display-only — mount validates `--fs-driver`
/// itself, never the picker.
///
/// Scope filter: ntfsmac mounts only NTFS + BitLocker + ext2/3/4 (exFAT is excluded — macOS
/// already reads/writes it natively), so `allowedFsTypes` drops the rest client-side. Mirrors
/// `NTFSMAC_ALLOWED_FS_TYPES` in cli/lib/list-drives.sh — bash and Swift can't share source,
/// two impls kept in sync deliberately.
public enum DriveListParser {
    /// Filesystems ntfsmac mounts: Windows (WINDOWS_FS_TYPES minus exfat — macOS already
    /// reads/writes exFAT) + ext2/3/4 (kernel auto-detect, no --fs-driver). Keep in sync with
    /// `NTFSMAC_ALLOWED_FS_TYPES` in cli/lib/list-drives.sh.
    static let allowedFsTypes: Set<String> = ["ntfs", "BitLocker", "ext", "ext2", "ext3", "ext4"]

    /// Captures the TYPE+NAME columns as one blob (group 1), then size (group 2) and ident
    /// (group 3) from the right. Splitting TYPE from NAME positionally is fragile (both are
    /// multi-word, space-padded to fixed widths) and unnecessary: ident is unambiguous from
    /// the right, and fstype is derived from the blob's prefix by `deriveFsTypeAndLabel`.
    private static let partitionLine = try! NSRegularExpression(
        pattern: #"^\s*\d+:\s+(.*?)(?:\s+|\s*(?=\*[0-9]))(\*?[0-9.]+\s+\S+)\s+(\S+)\s*$"#
    )

    public static func parse(_ output: String) -> [Drive] {
        output.split(separator: "\n", omittingEmptySubsequences: true).compactMap { parseLine(String($0)) }
    }

    private static func parseLine(_ line: String) -> Drive? {
        let range = NSRange(line.startIndex..., in: line)
        guard let match = partitionLine.firstMatch(in: line, range: range),
              let blob = capture(match, 1, in: line),
              let size = capture(match, 2, in: line),
              let ident = capture(match, 3, in: line),
              validateDevice(ident)
        else { return nil }

        let (fsType, label) = deriveFsTypeAndLabel(blob)
        guard allowedFsTypes.contains(fsType) else { return nil }
        let cleanSize = size.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "*", with: "")
        return Drive(identifier: ident, fsType: fsType, label: label, size: cleanSize)
    }

    /// Splits the TYPE+NAME blob into (fstype, label). "Microsoft Basic Data" is the GPT type
    /// for ntfs (and exfat, but exfat is out of scope — when blkid resolves exfat it surfaces as
    /// "exfat" and is dropped by `allowedFsTypes`; the rare GPT-fallback case can't distinguish
    /// ntfs from exfat, same limitation as the server's `--microsoft` filter). "Windows_NTFS"
    /// is the corresponding MBR type emitted by real external disks. Match both as prefixes so
    /// NTFS survives even when blkid's fs_type is empty. "BitLocker" is its own partition type.
    /// Everything else is a blkid single-token fstype (ext2/3/4, sometimes ntfs) plus the label.
    private static func deriveFsTypeAndLabel(_ blob: String) -> (fsType: String, label: String) {
        let trimmed = blob.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("Microsoft Basic Data") {
            let label = trimmed.dropFirst("Microsoft Basic Data".count).trimmingCharacters(in: .whitespaces)
            return ("ntfs", label)
        }
        if trimmed.hasPrefix("Windows_NTFS") {
            let label = trimmed.dropFirst("Windows_NTFS".count).trimmingCharacters(in: .whitespaces)
            return ("ntfs", label)
        }
        if trimmed.hasPrefix("BitLocker") {
            let label = trimmed.dropFirst("BitLocker".count).trimmingCharacters(in: .whitespaces)
            return ("BitLocker", label)
        }
        // GPT type name "Linux Filesystem" (GUID 0FC63DAF-...) is what darwin::augment_line falls
        // back to when blkid can't resolve the ext superblock (darwin.rs fs_type.unwrap_or(
        // part_type); the name is in LINUX_PART_TYPES, mod.rs). One GPT type covers ALL ext
        // versions — ext2, ext3, ext4 — Apple diskutil does not distinguish them, so the GPT
        // name can't either. Map to a generic "ext" fstype (kernel auto-detects at mount; no
        // --fs-driver needed). The single-token branch would grab "Linux" and the allow-set
        // would reject the row — the ext equivalent of the NTFS "Microsoft Basic Data" bug.
        if trimmed.hasPrefix("Linux Filesystem") {
            let label = trimmed.dropFirst("Linux Filesystem".count).trimmingCharacters(in: .whitespaces)
            return ("ext", label)
        }
        let parts = trimmed.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        let fsType = parts.isEmpty ? "" : String(parts[0])
        let label = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespaces) : ""
        return (fsType, label)
    }

    private static func capture(_ match: NSTextCheckingResult, _ index: Int, in line: String) -> String? {
        guard let range = Range(match.range(at: index), in: line) else { return nil }
        return String(line[range])
    }
}

/// Polls `anylinuxfs list` on an interval plus on-demand (Refresh ↻ button,
/// GUI-PLAN.md "Popover — idle"). anylinuxfs 0.18.0 can return no rows for an unfiltered `list`
/// on macOS even though each family-specific probe finds the disk, so production combines
/// `list --microsoft` and `list --linux`. `DriveListParser.allowedFsTypes` then filters to
/// ntfsmac's narrower scope (NTFS-family + ext2/3/4) client-side. Reuses `HelperShared`'s
/// `PrivilegedCommandRunning`/`RealCommandRunner` seam (already used by `HelperService`) instead
public enum AlpineRuntimeCacheState: Sendable, Equatable {
    case initialized
    case notInitialized
    case incomplete
}

/// Seam over privileged drive listing via the Helper daemon.
@MainActor
public protocol DriveListingHelper: Sendable {
    func listDrives() async throws -> CommandResult
}

extension HelperClient: DriveListingHelper {}

/// `DriveListParser.allowedFsTypes` filters to ntfsmac's narrower scope (NTFS-family + ext2/3/4) client-side.
/// Reuses `HelperShared`'s `PrivilegedCommandRunning`/`RealCommandRunner` seam (already used by `HelperService`)
/// instead of a second process-spawn helper — this call itself is unprivileged, only the runner shape
/// is reused. Production scans run away from the main actor because the first VM-backed list can
/// take long enough to make the menu-bar popover appear hung.
@MainActor
public final class DriveScanner: ObservableObject {
    @Published public private(set) var drives: [Drive] = []
    @Published public private(set) var lastError: String?
    @Published public private(set) var isInitializingRuntime: Bool = false
    @Published public var isPopoverVisible: Bool = false
    /// Devices ntfsmac currently has mounted. When every listed drive is in here and no disk
    /// event arrived, the visible-popover safety-net timer skips its scan (T15).
    @Published public var mountedDeviceIDs: Set<String> = []

    // An explicit runner is the deterministic test/demo seam and remains actor-bound because the
    // shared protocol is intentionally not Sendable. Production leaves this nil and creates the
    // concrete value inside the detached operation, so no non-Sendable instance crosses actors.
    private let runner: (any PrivilegedCommandRunning)?
    private let helper: (any DriveListingHelper)?
    private let anylinuxfsPath: String
    private let scanTimeout: TimeInterval
    private let firstRunTimeout: TimeInterval
    private let cacheStateProvider: @MainActor () -> AlpineRuntimeCacheState
    private let cachePreserver: @MainActor () -> Bool
    private var pollTask: Task<Void, Never>?
    private var inFlightRefreshTask: Task<Void, Never>?
    private var setupTask: Task<Void, Never>?
    private let diskEvents: (any DiskEventMonitoring)?
    private let debounceInterval: Duration
    private var diskEventsStarted = false
    private var debounceTask: Task<Void, Never>?
    /// True between `stopPolling()` and `startPolling()` (a mount/unlock is running). anylinuxfs
    /// holds a single-instance lock, so disk events must not start a `list` then.
    private var scanningSuspended = false
    private var diskEventSinceLastScan = false
    /// A debounced event scan is scheduled; the timer leaves the work to it.
    private var debouncedScanPending = false

    public init(
        runner: (any PrivilegedCommandRunning)? = nil,
        helper: (any DriveListingHelper)? = nil,
        anylinuxfsPath: String = resolveAnylinuxfsPath(),
        scanTimeout: TimeInterval = 10,
        firstRunTimeout: TimeInterval? = nil,
        cacheStateProvider: (@MainActor () -> AlpineRuntimeCacheState)? = nil,
        cachePreserver: (@MainActor () -> Bool)? = nil,
        diskEvents: (any DiskEventMonitoring)? = nil,
        debounceInterval: Duration = .milliseconds(1500)
    ) {
        self.runner = runner
        self.diskEvents = diskEvents
        self.debounceInterval = debounceInterval
        self.helper = helper
        self.anylinuxfsPath = anylinuxfsPath
        self.scanTimeout = scanTimeout
        self.firstRunTimeout = firstRunTimeout ?? (scanTimeout < 1 ? scanTimeout : 240)
        if let cacheStateProvider {
            self.cacheStateProvider = cacheStateProvider
        } else if runner != nil {
            self.cacheStateProvider = { .initialized }
        } else {
            self.cacheStateProvider = { Self.defaultCacheState() }
        }
        self.cachePreserver = cachePreserver ?? { Self.defaultPreserveCache() }
    }

    deinit {
        pollTask?.cancel()
        inFlightRefreshTask?.cancel()
        setupTask?.cancel()
        debounceTask?.cancel()
        diskEvents?.stop()
    }

    public func checkCacheState() -> AlpineRuntimeCacheState {
        cacheStateProvider()
    }

    public func simulateInitializingRuntime(_ initializing: Bool) {
        self.isInitializingRuntime = initializing
    }

    public func waitForCurrentSetup() async {
        if let setupTask {
            await setupTask.value
        } else if let inFlightRefreshTask {
            await inFlightRefreshTask.value
        }
    }

    private func awaitTaskWithCallerCancellation(_ task: Task<Void, Never>) async {
        guard !Task.isCancelled else { return }
        let state = os.OSAllocatedUnfairLock<(resumed: Bool, continuation: CheckedContinuation<Void, Never>?)>(
            initialState: (resumed: false, continuation: nil)
        )
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let alreadyCancelled = state.withLock { s -> Bool in
                    if s.resumed {
                        return true
                    }
                    s.continuation = continuation
                    return false
                }
                if alreadyCancelled {
                    continuation.resume()
                    return
                }
                Task {
                    await task.value
                    let contToResume = state.withLock { s -> CheckedContinuation<Void, Never>? in
                        if !s.resumed {
                            s.resumed = true
                            let c = s.continuation
                            s.continuation = nil
                            return c
                        }
                        return nil
                    }
                    contToResume?.resume()
                }
            }
        } onCancel: {
            let contToResume = state.withLock { s -> CheckedContinuation<Void, Never>? in
                if !s.resumed {
                    s.resumed = true
                    let c = s.continuation
                    s.continuation = nil
                    return c
                }
                return nil
            }
            contToResume?.resume()
        }
    }

    public func refresh() async {
        diskEventSinceLastScan = false
        if let setupTask {
            await awaitTaskWithCallerCancellation(setupTask)
            return
        }

        var state = cacheStateProvider()
        if state == .incomplete {
            _ = cachePreserver()
            state = cacheStateProvider()
            if state == .incomplete {
                state = .notInitialized
            }
        }

        if state != .initialized {
            isInitializingRuntime = true
            let task = Task.detached(priority: .userInitiated) { [weak self] in
                guard let self else { return }
                await self.performFirstRunSetup()
            }
            self.setupTask = task
            await awaitTaskWithCallerCancellation(task)
            return
        }

        if let existing = inFlightRefreshTask {
            await awaitTaskWithCallerCancellation(existing)
            return
        }
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            await self.performStandardScan()
        }
        inFlightRefreshTask = task
        await awaitTaskWithCallerCancellation(task)
        inFlightRefreshTask = nil
    }

    private func performFirstRunSetup() async {
        defer {
            isInitializingRuntime = false
            setupTask = nil
        }

        var binaryToRun = anylinuxfsPath
        if runner == nil && !FileManager.default.isExecutableFile(atPath: binaryToRun) {
            let deadline = Date().addingTimeInterval(5)
            while Date() < deadline && !FileManager.default.isExecutableFile(atPath: binaryToRun) {
                try? await Task.sleep(nanoseconds: 200_000_000)
                let resolved = resolveAnylinuxfsPath()
                if FileManager.default.isExecutableFile(atPath: resolved) {
                    binaryToRun = resolved
                    break
                }
            }
        }

        let probeResult: CommandResult
        if let runner {
            probeResult = runner.run(binaryToRun, ["list"])
        } else {
            probeResult = await Self.runOffMain(
                binaryToRun,
                ["list"],
                timeout: firstRunTimeout
            )
        }
        applyResults([probeResult])
    }

    private func performStandardScan() async {
        if let helper {
            do {
                let helperResult = try await helper.listDrives()
                if helperResult.exitCode == 0 {
                    applyResults([helperResult])
                    return
                }
            } catch {
                // Helper unavailable, not installed yet, or error; fall through to unprivileged runner
            }
        }

        let microsoft: CommandResult
        let linux: CommandResult
        if let runner {
            microsoft = runner.run(anylinuxfsPath, ["list", "--microsoft"])
            linux = runner.run(anylinuxfsPath, ["list", "--linux"])
        } else {
            // anylinuxfs enforces a global single-instance lock. Running the two family probes
            // concurrently makes one nondeterministically fail with "another instance is already
            // running"; when the empty Linux probe wins, the GUI incorrectly publishes no drives.
            // Keep both calls off the main actor, but sequence them behind one detached operation.
            (microsoft, linux) = await Self.runBothOffMain(
                anylinuxfsPath,
                timeout: scanTimeout
            )
        }
        applyResults([microsoft, linux])
    }

    private func applyResults(_ results: [CommandResult]) {
        let successfulResults = results.filter { $0.exitCode == 0 }
        if !successfulResults.isEmpty {
            var seenIdentifiers = Set<String>()
            drives = successfulResults
                .flatMap { DriveListParser.parse($0.output) }
                .filter { seenIdentifiers.insert($0.identifier).inserted }
        }

        let failedResults = results.filter { $0.exitCode != 0 }
        if failedResults.isEmpty {
            lastError = nil
        } else {
            lastError = failedResults
                .map(\.output)
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
        }
    }

    public static func defaultCacheState(
        profileDirectory: URL = appProfileDirectory(home: FileManager.default.homeDirectoryForCurrentUser)
    ) -> AlpineRuntimeCacheState {
        let fileManager = FileManager.default
        let anylinuxfsDir = profileDirectory
        guard let contents = try? fileManager.contentsOfDirectory(atPath: anylinuxfsDir.path) else {
            return .notInitialized
        }
        let activeAlpineDirs = contents.filter { $0.hasPrefix("alpine-") && !$0.contains(".preserved-") }
        guard !activeAlpineDirs.isEmpty else {
            return .notInitialized
        }
        for dirName in activeAlpineDirs {
            let base = anylinuxfsDir.appendingPathComponent(dirName)
            let marker = base.appendingPathComponent("rootfs.ver")
            let bash = base.appendingPathComponent("rootfs/bin/bash")
            let nfsd = base.appendingPathComponent("rootfs/usr/sbin/rpc.nfsd")
            if fileManager.fileExists(atPath: marker.path) &&
               fileManager.fileExists(atPath: bash.path) &&
               fileManager.fileExists(atPath: nfsd.path) {
                return .initialized
            }
        }
        return .incomplete
    }

    public static func defaultPreserveCache(
        profileDirectory: URL = appProfileDirectory(home: FileManager.default.homeDirectoryForCurrentUser)
    ) -> Bool {
        let fileManager = FileManager.default
        let anylinuxfsDir = profileDirectory
        guard let contents = try? fileManager.contentsOfDirectory(atPath: anylinuxfsDir.path) else {
            return false
        }
        let incompleteDirs = contents.filter { $0.hasPrefix("alpine-") && !$0.contains(".preserved-") }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withYear, .withMonth, .withDay, .withTime]
        let stamp = formatter.string(from: Date()).replacingOccurrences(of: ":", with: "")
        var preservedAny = false
        for dirName in incompleteDirs {
            let source = anylinuxfsDir.appendingPathComponent(dirName)
            let target = anylinuxfsDir.appendingPathComponent("\(dirName).preserved-\(stamp)")
            do {
                try fileManager.moveItem(at: source, to: target)
                preservedAny = true
            } catch {
                // Ignore if cannot move
            }
        }
        return preservedAny
    }

    /// Scans once now, then (T15):
    /// - on DiskArbitration appeared/disappeared events, debounced, which is the only time the list
    ///   can change;
    /// - while the popover is visible, every `interval` as a safety net, skipped while every listed
    ///   drive is already mounted and no disk event arrived;
    /// - while the popover is hidden, never on a timer, even with drives mounted. Mounted-state
    ///   truth comes from `MountController`'s snapshot, not from `list`.
    public func startPolling(interval: Duration = .seconds(15)) {
        scanningSuspended = false
        startDiskEventsIfNeeded()
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            var isFirstPass = true
            while !Task.isCancelled {
                guard let self else { break }
                if !self.isInitializingRuntime && self.setupTask == nil
                    && (isFirstPass || self.timerScanNeeded) {
                    await self.refresh()
                }
                isFirstPass = false
                guard !Task.isCancelled, self.isPopoverVisible else { break }
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, self.isPopoverVisible else { break }
            }
        }
    }

    private var timerScanNeeded: Bool {
        if debouncedScanPending { return false }
        if diskEventSinceLastScan || drives.isEmpty { return true }
        return !drives.allSatisfy { mountedDeviceIDs.contains($0.identifier) }
    }

    private func startDiskEventsIfNeeded() {
        guard !diskEventsStarted, let diskEvents else { return }
        diskEventsStarted = true
        diskEvents.start { [weak self] in
            Task { @MainActor [weak self] in self?.handleDiskEvent() }
        }
    }

    /// Debounced: a plug-in fires one event per partition, so a burst collapses into one scan.
    private func handleDiskEvent() {
        diskEventSinceLastScan = true
        guard !scanningSuspended else { return }
        debounceTask?.cancel()
        debouncedScanPending = true
        debounceTask = Task { [weak self, debounceInterval] in
            try? await Task.sleep(for: debounceInterval)
            guard !Task.isCancelled, let self else { return }
            self.debouncedScanPending = false
            guard !self.scanningSuspended, !self.isInitializingRuntime, self.setupTask == nil else { return }
            await self.refresh()
        }
    }

    public func setPopoverVisible(_ visible: Bool) {
        let changed = (self.isPopoverVisible != visible)
        self.isPopoverVisible = visible
        if changed && visible {
            startPolling()
        }
    }

    /// Suspends every scan (timer and disk events) until `startPolling()`; used around mounts.
    public func stopPolling() {
        scanningSuspended = true
        pollTask?.cancel()
        pollTask = nil
        debounceTask?.cancel()
        debounceTask = nil
        debouncedScanPending = false
    }

    private nonisolated static func runBothOffMain(
        _ executablePath: String,
        timeout: TimeInterval
    ) async -> (CommandResult, CommandResult) {
        await Task.detached(priority: .userInitiated) {
            let runner = RealCommandRunner()
            let microsoft = runner.run(executablePath, ["list", "--microsoft"], timeout: timeout)
            let linux = runner.run(executablePath, ["list", "--linux"], timeout: timeout)
            return (microsoft, linux)
        }.value
    }

    private nonisolated static func runOffMain(
        _ executablePath: String,
        _ arguments: [String],
        timeout: TimeInterval
    ) async -> CommandResult {
        await Task.detached(priority: .userInitiated) {
            RealCommandRunner().run(executablePath, arguments, timeout: timeout)
        }.value
    }
}
