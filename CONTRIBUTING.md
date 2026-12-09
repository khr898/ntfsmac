# Contributing

## Before you start

Read [`docs/dev/PLAN.md`](docs/dev/PLAN.md) (architecture, phases, build order) and, for GUI work,
[`GUI-PLAN.md`](GUI-PLAN.md) (button-level spec). Build order is fixed — CLI (Phase 0 → V →
1 → 2) before any Phase 3 GUI work — don't jump ahead. [`CLAUDE.md`](CLAUDE.md) /
[`AGENTS.md`](AGENTS.md) has the non-negotiables (driver default, transport, signing,
privilege boundary) — don't re-litigate those in a PR without discussion first.

## Setup

- Apple Silicon Mac, macOS 13.0+. No Intel fallback is supported or planned.
- Clone with submodules: `git clone --recurse-submodules <repo-url>` (or
  `git submodule update --init` after a plain clone — `vendor/src/anylinuxfs` is a
  submodule).
- CLI build/install: `./install.sh` (refuses non-arm64, ad-hoc signs, strips quarantine
  xattrs).
- The Linux guest (`vendor/guest/guest.tar.zst`) isn't in git. Without it, `./install.sh` still
  works and the first mount downloads Alpine instead. To bundle it like a release does (offline
  first mount, and required by `./build.command`), run `build/build-all.sh`, then
  `build/build-guest.sh`. It boots the guest once on this Mac, so it needs network access and
  a Mac that allows virtualization (not inside a VM). Behind a proxy, export `HTTPS_PROXY` (or
  `NTFSMAC_PROXY`) first: the build passes it to the Alpine image pull and to `apk` in the
  guest. It empties logs and caches, refuses to archive a guest that holds
  your home path, user or host name, or a URL with a password, and gives the same sha256 for
  the same guest. If `build/guest.lock` then changes, you built a different guest from the
  committed one: don't commit it unless you're releasing.
- GUI build: `swift build` via `Package.swift`, or open in Xcode.
- Interactive release build: double-click `build.command`, or run
  `./build.command [cli|gui|both]`. It reuses the repository's existing build scripts and
  writes verified CLI and/or GUI artifacts under `dist/`; it does not install them. Missing
  command-line dependencies are offered for installation only after explicit confirmation;
  full Xcode remains an Apple/App Store installation.

## Testing

- Manual test guide (real hardware, outside a sandboxed agent environment):
  [`docs/dev/TESTING.md`](docs/dev/TESTING.md).
- Automated: `.github/workflows/ci.yml` runs on push/PR.

## Making changes

- Keep the CLI and GUI in sync with `PLAN.md`/`GUI-PLAN.md` — if a change drifts from what
  those docs specify, update the doc in the same PR, don't silently diverge.
- Every mount/unmount/pf/route control change must keep going through the SMJobBless XPC
  helper — see [`SECURITY.md`](SECURITY.md).
- Device identifiers must stay validated against `^disk[0-9]+(s[0-9]+)?$` in both CLI and
  GUI/helper before any shell invocation.

## Releasing

1. Rebuild the guest when the Alpine pin or the package set changes, and whenever Alpine
   publishes a security advisory for a package in `build/guest-manifest.txt`:
   `build/build-guest.sh` (needs this Mac's hypervisor and network), then
   `build/guest-source.sh`. Commit the new `build/guest.lock` and `build/guest-manifest.txt`.
2. `./build.command both`. Packaging refuses to run without a guest that matches
   `build/guest.lock` and this checkout's runtime version.
3. Rename the artifacts to `ntfsmac-cli-v<version>.tar.gz` and `ntfsmac-gui-v<version>.dmg`
   (`<version>` = `CFBundleShortVersionString.CFBundleVersion` from `gui/Info.plist`), and attach
   both to the `v<major.minor>` GitHub release, plus `vendor/guest/ntfsmac-guest-source.tar` (the
   GPL source for the guest's packages, see `THIRD_PARTY_LICENSES.md`).
4. Point the tap at the release:
   `build/update-tap.sh --tap ../homebrew-ntfsmac --version <version> --cli <tarball> --dmg <dmg>`.
   It checks the CLI tarball carries the guest and not the source bundle, and edits only the tap
   checkout. Run the tap's `bats tests`, then commit and push it yourself.

## Pull requests

- Conventional commit-style messages (`feat:`, `fix:`, `refactor:`, …).
- Note which `PLAN.md`/`GUI-PLAN.md` unit(s) the change addresses, if any.
- Security-sensitive changes (XPC helper, privilege boundary, pf/route handling) should call
  that out explicitly in the PR description.
