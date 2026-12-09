# ntfsmac

NTFS read/write (and ext2/3/4) on Apple Silicon macOS — no kernel extension, no SIP changes.

macOS can't write to NTFS. The usual fixes are a kernel extension or a paid driver. ntfsmac
takes a third path: a small Linux microVM ([`anylinuxfs`](https://github.com/nohajc/anylinuxfs),
running `ntfs-3g`) does the writing, and macOS mounts the drive from it over NFS on a private,
host-only network. It comes as a command-line tool and a menu-bar app.

<div align="center">
  <table>
    <tr>
      <td valign="middle" align="center"><img src="docs/screenshots/ss1.jpg" alt="ntfsmac popup screenshot 1" width="250"></td>
      <td valign="middle" align="center"><img src="docs/screenshots/ss2.jpg" alt="ntfsmac popup screenshot 2" width="250"></td>
      <td valign="middle" align="center"><img src="docs/screenshots/ss3.jpg" alt="ntfsmac popup screenshot 3" width="250"></td>
    </tr>
  </table>
</div>

## Features

**Drives**
- Read/write NTFS, plus ext2, ext3 and ext4 (detected automatically).
- BitLocker-encrypted volumes, unlocked with your password or 48-digit recovery key.
- Partitions (`disk4s1`) and unpartitioned whole disks (`disk4`, e.g. BitLocker To Go sticks).
- Several drives mounted at once, each with its own status and speed.
- Read-only mounts, and an opt-in kernel `ntfs3` driver (`ntfs-3g` is the default).

**App**
- Menu-bar app, no Dock icon. The icon shows the state at a glance: grey idle, blue mounting,
  green mounted, yellow read-only (the drive needs a Windows check), red error.
- Unlock BitLocker drives from the popover, including from the read-only banner.
- Guides you through Full Disk Access on setup.
- Updates itself from Settings, and won't restart while a drive is mounted.

**Setup and updates**
- Works offline from the first mount: releases ship the Linux guest system.
- Install with Homebrew: a formula for the CLI, a cask for the app.
- The CLI and the app are separate products. Install either or both; they never share files,
  settings or the guest, and uninstalling one leaves the other alone.
- Updates install fresh: nothing from the previous version is left behind.
- Uninstalling removes everything ntfsmac created.

**Network and privacy**
- Nothing is downloaded after install: the Linux guest ships with the app and the CLI, so
  restrictive networks and proxies don't matter.
- Works alongside iCloud Private Relay and VPNs.
- Each mount gets its own firewall rules and network route, and removing them never touches
  another mount's.
- Admin approval is asked for every privileged action and never kept between actions.
- Diagnostics for bug reports, free of local paths and network details.

## Requirements

- Apple Silicon Mac (no Intel support).
- macOS 13 Ventura or later.

## Install

```sh
brew tap khr898/ntfsmac
brew install ntfsmac          # command-line tool
brew install --cask ntfsmac   # menu-bar app
```

Or download the `.dmg` from [Releases](../../releases).

## Usage

```sh
ntfsmac mount [disk4s1] [mount_point]   # omit the disk to pick from a list
ntfsmac unmount [disk4s1]               # omit to pick from mounted drives
ntfsmac diagnose [--json]               # read-only health check
ntfsmac uninstall                       # removes the CLI, its guest, settings and logs
ntfsmac help
```

Mount options:

| Option | Effect |
| --- | --- |
| `--read-only` | Mount read-only. |
| `--fs-driver ntfs3` | Use the kernel `ntfs3` driver instead of `ntfs-3g`. |
| `--bitlocker-credential-stdin` | Read the BitLocker password or recovery key from stdin. |
| `--preserve-private-relay` | Keep iCloud Private Relay and VPNs running during the mount. |
| `--ignore-permissions` | Files appear owned by you (applied automatically to ext drives). |

### BitLocker

In the app, click **Mount** on a drive marked `BitLocker` and enter your password or recovery
key. In the CLI, `ntfsmac mount disk4s1` asks for it without echoing. For scripts, pipe it in:

```sh
op read "op://vault/drive/password" | ntfsmac mount disk4s1 --bitlocker-credential-stdin
```

The key is never saved, and never appears in shell history, process listings or logs.

## Troubleshooting

Run `ntfsmac diagnose` first (in the app: **Diagnose**). It only reads, never changes anything.
Fix the first line it marks as a problem; `overall: degraded` means one of them failed.

- **Missing or quarantined binaries, kernel or version mismatch**: reinstall
  (`brew reinstall ntfsmac`, or reinstall the app).
- **`vmnet bridge: down` while mounting**: approve the network permission prompt and retry.
  It's normally `down` when nothing is mounted.
- **Full Disk Access**: macOS may list the helper as `com.khr898.ntfsmac.helper` with a
  generic icon. That's ntfsmac; enable it.
- **`Operation not permitted` from Terminal on a mounted drive**: the drive is writable, but
  Terminal needs Full Disk Access to write to it (System Settings → Privacy & Security → Full
  Disk Access). Finder works without it.
- **"An older ntfsmac helper is still installed"**: macOS won't replace a helper that reports
  a higher build number than the app's. Remove it, then press **Retry** in the app:

  ```bash
  sudo launchctl bootout system/com.khr898.ntfsmac.helper
  sudo rm -f /Library/LaunchDaemons/com.khr898.ntfsmac.helper.plist /Library/PrivilegedHelperTools/com.khr898.ntfsmac.helper
  ```
- **"The disk you attached was not readable"**: usually a BitLocker or unpartitioned drive.
  Mount it by its whole-disk name, e.g. `ntfsmac mount disk4`.

Filing a bug? Attach `ntfsmac diagnose --json` (in the app: ⌘-click **Diagnose** to save it),
your macOS version and Mac model, and the disk identifier you used. Security issues go through
[SECURITY.md](SECURITY.md), not public issues.

## How it works

```
macOS ── NFS (soft mount) ──> private vmnet bridge ──> Linux microVM ── ntfs-3g ──> drive
```

Everything that mounts, unmounts or changes firewall and route state goes through one
privileged helper; the app never runs `sudo` itself. ntfsmac is ad-hoc signed (no paid Apple
Developer account, no notarization), so it's distributed only through its own Homebrew tap and
GitHub Releases.

### Why the password prompts?

ntfsmac never keeps admin rights between actions. Each privileged action asks macOS for
approval scoped to that one action, so nothing else on your Mac can reuse it.

| Action | Prompt |
| --- | --- |
| Mount or unmount a drive | every time |
| Unmount all / quit with drives mounted | once |
| First-time setup, uninstall from the app | once |
| Listing drives, status, Full Disk Access check | never |
| CLI `mount` / `unmount` / `uninstall` | every time |

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md). Using an AI coding agent? Start with
[CLAUDE.md](CLAUDE.md) (also [AGENTS.md](AGENTS.md)).

## License

MIT — see [LICENSE](LICENSE). Third-party components: [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md).
