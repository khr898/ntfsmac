# Security Policy

ntfsmac runs a privileged XPC helper (SMJobBless) that can mount/unmount filesystems and
touch `pf`/route state, and drives a Linux microVM with a host-only network bridge. Treat
anything in `helper/`, `gui/Helper/`, `gui/FirstRun/`, and the mount/unmount CLI paths as
security-sensitive.

The root mount transaction owns and measures one PF child anchor, PF enable reference, and optional
exact VPN-bypass route per session before the backend NFS readiness check can complete. The GUI's
two SECURITY rows ("Network isolated", "pf firewall rules loaded") show that measured state, re-checked
live through the helper's read-only `securityStatus` call: a ✓ only for `enforced` (or `notRequired`
when iCloud Private Relay is deliberately kept), a filled ✗ for `notEnforced`, and an outline ✗ when
the state couldn't be verified. A VPN that captured the guest route turns "Network isolated" into ✗.

## Reporting a vulnerability

Please **do not** open a public GitHub issue for a suspected vulnerability. Instead, email
the maintainer directly or use GitHub's private
[security advisory](../../security/advisories/new) form for this repo. Include:

- Affected component (CLI, GUI, XPC helper, or the vendored microVM path).
- Steps to reproduce, and the macOS/hardware combination it was found on.
- Impact you'd expect (e.g. privilege escalation, arbitrary mount target, network bridge
  escape).

Expect an acknowledgment within a few days. This is a solo-maintained project — response
time isn't SLA-backed, but security reports get priority over feature work.

## Scope notes

- **Signing:** ad-hoc only (`codesign -s -`), no notarization. That's a known, accepted
  trust-model limitation (see `CLAUDE.md`'s non-negotiables) — reports that just restate
  "this isn't notarized" without a concrete exploit path aren't actionable findings.
- **Device validation:** every command path validates device identifiers against
  `^disk[0-9]+(s[0-9]+)?$` before any shell invocation, in both the CLI and the GUI/helper. A
  bypass of that check is a valid, high-priority report.
- **Privilege boundary:** every mount/unmount/pf/route action must route through the
  SMJobBless XPC helper. A code path that shells out to `sudo` directly from GUI code, or an
  XPC caller-identity check that can be spoofed, is a valid, high-priority report.
- **Homebrew CLI trust model:** `sudo ntfsmac mount` from the Homebrew tap runs scripts and
  binaries out of `/opt/homebrew/Cellar/ntfsmac/…`, which belongs to the user who installed
  Homebrew. That user — or anything running as them — can change what root executes there; this is
  true of every Homebrew tool you run with `sudo` and isn't treated as a vulnerability. The CLI does
  refuse to run as root from a tree that *another* account can write (world-writable anywhere in the
  chain, group-writable outside wheel/admin, or owned by a third user). For a root-owned install,
  use `install.sh` or the GUI (`/usr/local/ntfsmac`, which `install.sh` refuses to populate unless
  `/usr/local` and its parents are root-owned and not writable by others). The GUI's privileged
  helper never runs anything from Homebrew paths.
- **Files in your home:** root-run install steps never take ownership of or write through paths in
  your home directory (`~/.anylinuxfs`); the proxy setting is written as you. A `--proxy` value must
  be a plain `scheme://[user[:pass]@]host[:port]` URL.
- **Session ownership:** PF anchors, PF enable references, and VPN-bypass routes are per mount.
  Teardown must never flush global PF state, delete a default route, or release another active
  session's resources. Cleanup that cannot be proven stays retryable and non-green.
