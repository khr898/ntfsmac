#!/usr/bin/env bats
# The anylinuxfs build copy watches the source partition while a mount is up: when DiskArbitration
# reports it gone (surprise unplug), the stale NFS share is force-unmounted and the VM is told to
# quit, instead of the mount lingering with I/O errors until someone runs `ntfsmac unmount`.
# Host-side only (cmd_mount.rs + diskutil/darwin.rs), so it is not a guest-profile input.

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  SRC="${NTFSMAC_TEST_ANYLINUXFS_SRC:-$REPO_ROOT/vendor/src/anylinuxfs}"
  [ -f "$SRC/anylinuxfs/src/cmd_mount.rs" ] || skip "anylinuxfs submodule not checked out"
  WORK="$(mktemp -d "${BATS_TMPDIR:-${TMPDIR:-/tmp}}/unplug-watch.XXXXXX")"
  mkdir -p "$WORK/anylinuxfs"
  cp -R "$SRC/anylinuxfs/src" "$WORK/anylinuxfs/src"
}

teardown() {
  if [ -n "${WORK:-}" ]; then rm -rf "$WORK"; fi
}

patch_copy() {
  run bash -c 'source "$1/build/lib/patch-unplug-watch.sh"; patch_anylinuxfs_unplug_watch "$2"' _ "$REPO_ROOT" "$WORK"
}

@test "unplug watch: the wait after mount also stops when the source partition disappears" {
  patch_copy
  [ "$status" -eq 0 ]
  local d="$WORK/anylinuxfs/src/diskutil/darwin.rs"
  grep -qF 'pub fn wait_for_unmount_or_source_gone(' "$d"
  grep -qF '"DAMediaBSDName"' "$d"
  grep -qF 'crate::cmd_mount::ntfsmac_is_source_gone(' "$d"
  # the one wait is extended in place, not duplicated
  ! grep -qF 'pub fn wait_for_unmount(&self' "$d"
}

@test "unplug watch: a gone source force-unmounts the share before the VM is told to quit" {
  patch_copy
  [ "$status" -eq 0 ]
  local f="$WORK/anylinuxfs/src/cmd_mount.rs"
  [ "$(grep -c 'wait_for_unmount_or_source_gone(' "$f")" -eq 1 ]
  [ "$(grep -c 'event_session.wait_for_unmount(mount_point.real())' "$f")" -eq 0 ]
  local wait force quit
  wait="$(grep -n 'wait_for_unmount_or_source_gone(' "$f" | cut -d: -f1)"
  force="$(grep -n 'ntfsmac_force_unmount(mount_point.real())' "$f" | cut -d: -f1)"
  quit="$(grep -n '^                send_quit_cmd(&config.common, vm_native_ip)?;' "$f" | cut -d: -f1)"
  [ -n "$wait" ] && [ -n "$force" ] && [ -n "$quit" ]
  [ "$wait" -lt "$force" ] && [ "$force" -lt "$quit" ]
  # the force unmount goes through diskutil with fixed arguments only
  grep -qF 'Command::new("/usr/sbin/diskutil")' "$f"
  grep -qF '.args(["unmount", "force"])' "$f"
}

@test "unplug watch: patching twice is a no-op" {
  patch_copy
  [ "$status" -eq 0 ]
  cp "$WORK/anylinuxfs/src/cmd_mount.rs" "$WORK/once.rs"
  patch_copy
  [ "$status" -eq 0 ]
  cmp -s "$WORK/once.rs" "$WORK/anylinuxfs/src/cmd_mount.rs"
}

@test "unplug watch: a drifted wait site is a HARD-STOP" {
  sed -i '' 's/event_session.wait_for_unmount(mount_point.real());/event_session.wait_for_unmount(mount_point.real()); \/\/ drift/' \
    "$WORK/anylinuxfs/src/cmd_mount.rs"
  patch_copy
  [ "$status" -ne 0 ]
  [[ "$output" == *"HARD-STOP"* ]] || false
}

@test "unplug watch: source matching accepts only diskN/diskNsM and its own whole disk (rustc unit tests)" {
  command -v rustc >/dev/null || skip "rustc not installed"
  patch_copy
  [ "$status" -eq 0 ]
  sed -n '/^\/\/ ntfsmac-unplug-watch:begin$/,/^\/\/ ntfsmac-unplug-watch:end$/p' \
    "$WORK/anylinuxfs/src/cmd_mount.rs" > "$WORK/watch.rs"
  [ "$(wc -l < "$WORK/watch.rs")" -gt 10 ]
  run rustc --edition 2021 --test -o "$WORK/watch-test" "$WORK/watch.rs"
  [ "$status" -eq 0 ]
  run "$WORK/watch-test"
  [ "$status" -eq 0 ]
  [[ "$output" == *"test result: ok"* ]] || false
}

@test "unplug watch: build-all applies the patch, and it is not a guest-profile input" {
  grep -qF 'patch_anylinuxfs_unplug_watch "$CACHE_DIR"' "$REPO_ROOT/build/build-all.sh"
  ! grep -qF 'patch-unplug-watch.sh' "$REPO_ROOT/build/lib/guest-profile.sh"
}
