#!/usr/bin/env bats
# T19: opt-in `--performance` mount profile. Provisional profile = async NFS export only (the one
# knob T18 classifies risky-but-faster); it is never on by default, never on for read-only
# mounts, never switchable from the environment, and `soft` stays.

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
  export NTFSMAC_SKIP_MOUNT_VERIFY=1
}

teardown() {
  rm -rf "$STUB_DIR"
}

mount_line() {
  grep '^mount ' "$CALL_LOG"
}

@test "default mount is the balanced profile: no export override, no warning" {
  run "$SCRIPT" --fs-driver ntfs-3g disk2s1
  [ "$status" -eq 0 ]
  [[ "$output" == *"mount: profile=balanced"* ]] || false
  [[ "$output" != *"performance mode"* ]] || false
  run mount_line
  [[ "$output" != *"--nfs-export-opts"* ]] || false
  [[ "$output" != *"async"* ]] || false
}

@test "--performance exports async, keeps soft, warns and reports the profile" {
  run "$SCRIPT" --performance --fs-driver ntfs-3g disk2s1
  [ "$status" -eq 0 ]
  [[ "$output" == *"mount: performance mode — writes are acknowledged before reaching the disk; always eject before unplugging."* ]] || false
  [[ "$output" == *"mount: profile=performance"* ]] || false
  run mount_line
  [[ "$output" == *"--nfs-export-opts rw,async,no_subtree_check,no_root_squash,insecure"* ]] || false
  [[ "$output" == *"--nfs-options soft,nosuid,nodev,"* ]] || false
  [[ "$output" != *"hard"* ]] || false
}

@test "ext + --performance builds one export string instead of also passing --ignore-permissions" {
  run "$SCRIPT" --performance --ignore-permissions disk2s1
  [ "$status" -eq 0 ]
  run mount_line
  [[ "$output" == *"--nfs-export-opts rw,async,no_subtree_check,all_squash,anonuid=0,anongid=0,insecure"* ]] || false
  [[ "$output" != *"--ignore-permissions"* ]] || false
}

@test "ext without --performance still uses --ignore-permissions" {
  run "$SCRIPT" --ignore-permissions disk2s1
  [ "$status" -eq 0 ]
  run mount_line
  [[ "$output" == *"--ignore-permissions"* ]] || false
  [[ "$output" != *"--nfs-export-opts"* ]] || false
}

@test "read-only + --performance adds no write-side knob and says so" {
  run "$SCRIPT" --performance --read-only --fs-driver ntfs-3g disk2s1
  [ "$status" -eq 0 ]
  [[ "$output" == *"no effect on a read-only mount"* ]] || false
  [[ "$output" == *"mount: profile=balanced"* ]] || false
  run mount_line
  [[ "$output" != *"async"* ]] || false
  [[ "$output" != *"--nfs-export-opts"* ]] || false
  [[ "$output" == *"soft,ro,"* ]] || false
}

@test "--performance reaches the BitLocker credential path too" {
  run bash -c "printf 'key123\n' | '$SCRIPT' --performance --bitlocker-credential-stdin disk2s1"
  [ "$status" -eq 0 ]
  run mount_line
  [[ "$output" == *"--nfs-export-opts rw,async,"* ]] || false
  [[ "$output" != *"--key-file"* ]] || false
  run cat "$STUB_DIR/anylinuxfs.passphrase"
  [ "$output" == "key123" ]
}

@test "the environment cannot switch performance mode on" {
  NTFSMAC_PERFORMANCE=1 NTFSMAC_MOUNT_PROFILE=performance run "$SCRIPT" --fs-driver ntfs-3g disk2s1
  [ "$status" -eq 0 ]
  [[ "$output" == *"mount: profile=balanced"* ]] || false
  run mount_line
  [[ "$output" != *"async"* ]] || false
}

@test "usage lists --performance" {
  run "$SCRIPT" --no-such-flag disk2s1
  [ "$status" -ne 0 ]
  [[ "$output" == *"--performance"* ]] || false
}
