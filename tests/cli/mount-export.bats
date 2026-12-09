#!/usr/bin/env bats
# The guest NFS export stays anylinuxfs's default (sync) on every path. Performance mode (async
# export) was dropped before release: it acknowledged writes before they reached the disk, and the
# T18 matrix measured no safe speed-up to justify that (maintainer 2026-12-08).

setup() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  SCRIPT="$REPO_ROOT/cli/commands/mount.sh"
  STUB_DIR="$(mktemp -d)"
  CALL_LOG="$STUB_DIR/anylinuxfs.calls"

  cat > "$STUB_DIR/anylinuxfs" <<STUB
#!/bin/bash
echo "\$@" >> "$CALL_LOG"
[[ -n "\${ALFS_PASSPHRASE+x}" ]] && printf '%s\n' "\$ALFS_PASSPHRASE" >> "$STUB_DIR/anylinuxfs.passphrase"
exit 0
STUB
  cat > "$STUB_DIR/diskutil" <<STUB
#!/bin/bash
exit 1
STUB
  chmod +x "$STUB_DIR/anylinuxfs" "$STUB_DIR/diskutil"

  export PATH="$STUB_DIR:$PATH"
  export NTFSMAC_SKIP_ROOT_CHECK=1
  export NTFSMAC_SECURITY_STATE_DIR="$STUB_DIR/security-state"
  export HOME="$STUB_DIR/home"
  mkdir -p "$HOME/.anylinuxfs/alpine"
  # No bundled guest here: run as a developer install, the only kind allowed online first boot.
  mkdir -p "$STUB_DIR/dev-guest"
  : > "$STUB_DIR/dev-guest/online-setup-allowed"
  export NTFSMAC_GUEST_ARCHIVE_DIR="$STUB_DIR/dev-guest"
  export NTFSMAC_UPSTREAM_ANYLINUXFS_CELLARS="$STUB_DIR/no-such-cellar"
  export NTFSMAC_SKIP_MOUNT_VERIFY=1
}

teardown() {
  rm -rf "$STUB_DIR"
}

mount_line() {
  grep '^mount ' "$CALL_LOG"
}

@test "a default mount passes no export override and no profile line" {
  run "$SCRIPT" --fs-driver ntfs-3g disk2s1
  [ "$status" -eq 0 ]
  [[ "$output" != *"profile="* ]] || false
  [[ "$output" != *"performance"* ]] || false
  run mount_line
  [[ "$output" != *"--nfs-export-opts"* ]] || false
  [[ "$output" != *"async"* ]] || false
  [[ "$output" == *"--nfs-options soft,nosuid,nodev,"* ]] || false
}

@test "--performance is an unknown option: refused before anylinuxfs runs" {
  run "$SCRIPT" --performance --fs-driver ntfs-3g disk2s1
  [ "$status" -ne 0 ]
  [ ! -f "$CALL_LOG" ] || ! mount_line
}

@test "usage no longer lists --performance" {
  run "$SCRIPT" --no-such-flag disk2s1
  [ "$status" -ne 0 ]
  [[ "$output" != *"--performance"* ]] || false
}

@test "ext still uses --ignore-permissions, no export override" {
  run "$SCRIPT" --ignore-permissions disk2s1
  [ "$status" -eq 0 ]
  run mount_line
  [[ "$output" == *"--ignore-permissions"* ]] || false
  [[ "$output" != *"--nfs-export-opts"* ]] || false
}

@test "the BitLocker credential path exports sync too" {
  run bash -c "printf 'key123\n' | '$SCRIPT' --bitlocker-credential-stdin disk2s1"
  [ "$status" -eq 0 ]
  run mount_line
  [[ "$output" != *"--nfs-export-opts"* ]] || false
  [[ "$output" != *"async"* ]] || false
  run cat "$STUB_DIR/anylinuxfs.passphrase"
  [ "$output" == "key123" ]
}

@test "the environment cannot switch an async export on" {
  NTFSMAC_PERFORMANCE=1 NTFSMAC_MOUNT_PROFILE=performance run "$SCRIPT" --fs-driver ntfs-3g disk2s1
  [ "$status" -eq 0 ]
  run mount_line
  [[ "$output" != *"async"* ]] || false
}
