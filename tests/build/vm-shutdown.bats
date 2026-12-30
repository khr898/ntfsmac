#!/usr/bin/env bats
# Regression tests for build/lib/patch-vm-shutdown.sh (host-side anylinuxfs scratch patch
# replacing unbounded waitpid and premature API socket removal for issue #32).

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  SRC="${NTFSMAC_TEST_ANYLINUXFS_SRC:-$REPO_ROOT/vendor/src/anylinuxfs}"
  [ -f "$SRC/anylinuxfs/src/cmd_mount.rs" ] || skip "anylinuxfs submodule not checked out"
  WORK="$BATS_TEST_TMPDIR/vm-shutdown-cache"
  mkdir -p "$WORK/anylinuxfs"
  cp -R "$SRC/anylinuxfs/src" "$WORK/anylinuxfs/src"
}

patch_copy() {
  run bash -c 'source "$1/build/lib/patch-vm-shutdown.sh"; patch_anylinuxfs_vm_shutdown "$2"' _ "$REPO_ROOT" "$WORK"
}

@test "vm shutdown: patches unbounded waitpid and delays api socket removal" {
  patch_copy
  [ "$status" -eq 0 ]
  local cm="$WORK/anylinuxfs/src/cmd_mount.rs"
  grep -qF 'fn ntfsmac_wait_for_vm_bounded_with(' "$cm"
  grep -qF 'libc::WNOHANG' "$cm"
  grep -qF 'libc::SIGTERM' "$cm"
  grep -qF 'libc::SIGKILL' "$cm"
  grep -qF 'api_socket_cleanup_path' "$cm"
  ! grep -qF 'ntfsmac-vm-shutdown:begin' "$SRC/anylinuxfs/src/cmd_mount.rs"

  # Ensure api_socket_cleanup_path deferred.add appears BEFORE vmnet-helper termination and
  # vm_wait_action (LIFO order => socket stays discoverable until both have exited).
  local sock_line vm_wait_line net_helper_line
  sock_line="$(grep -n 'let cleanup_slot = api_socket_cleanup_path.clone();' "$cm" | cut -d: -f1)"
  net_helper_line="$(grep -n 'terminate_child(&mut net_helper_proc, net_helper_svc.name)' "$cm" | cut -d: -f1)"
  vm_wait_line="$(grep -n 'let vm_wait_action = deferred.add(' "$cm" | cut -d: -f1)"
  [ "$sock_line" -lt "$net_helper_line" ]
  [ "$net_helper_line" -lt "$vm_wait_line" ]
}

@test "vm shutdown: patching twice is an idempotent no-op" {
  patch_copy
  [ "$status" -eq 0 ]
  cp "$WORK/anylinuxfs/src/cmd_mount.rs" "$WORK/once.rs"
  patch_copy
  [ "$status" -eq 0 ]
  cmp -s "$WORK/once.rs" "$WORK/anylinuxfs/src/cmd_mount.rs"
}

@test "vm shutdown: drifted marker fails atomically with HARD-STOP" {
  sed -i '' 's/let api_socket_path: String;/let api_sock_path: String;/' "$WORK/anylinuxfs/src/cmd_mount.rs"
  cp "$WORK/anylinuxfs/src/cmd_mount.rs" "$WORK/before.rs"
  patch_copy
  [ "$status" -ne 0 ]
  [[ "$output" == *"HARD-STOP"* ]] || false
  cmp -s "$WORK/before.rs" "$WORK/anylinuxfs/src/cmd_mount.rs"
}

@test "vm shutdown: refuses a git checkout or symlinked source file" {
  mkdir -p "$WORK/.git"
  patch_copy
  [ "$status" -ne 0 ]
  [[ "$output" == *"HARD-STOP"* ]] || false
  rmdir "$WORK/.git"

  local link_work="$BATS_TEST_TMPDIR/symlink-cache"
  mkdir -p "$link_work/anylinuxfs/src"
  ln -s "$WORK/anylinuxfs/src/cmd_mount.rs" "$link_work/anylinuxfs/src/cmd_mount.rs"
  run bash -c 'source "$1/build/lib/patch-vm-shutdown.sh"; patch_anylinuxfs_vm_shutdown "$2"' _ "$REPO_ROOT" "$link_work"
  [ "$status" -ne 0 ]
  [[ "$output" == *"HARD-STOP"* ]] || false
}

@test "vm shutdown: composes cleanly with all existing host patches and is excluded from guest-profile" {
  grep -qF 'source "$SCRIPT_DIR/lib/patch-vm-shutdown.sh"' "$REPO_ROOT/build/build-all.sh"
  grep -qE '^  patch_anylinuxfs_vm_shutdown "\$CACHE_DIR" \|\| return 1' "$REPO_ROOT/build/build-all.sh"
  ! grep -qF 'patch-vm-shutdown.sh' "$REPO_ROOT/build/lib/guest-profile.sh"

  run bash -c '
    source "$1/build/lib/patch-unplug-watch.sh"
    source "$1/build/lib/patch-profile-dir.sh"
    source "$1/build/lib/patch-multibyte-labels.sh"
    source "$1/build/lib/patch-vm-shutdown.sh"
    patch_anylinuxfs_unplug_watch "$2"
    patch_anylinuxfs_profile_dir "$2"
    patch_anylinuxfs_multibyte_labels "$2"
    patch_anylinuxfs_vm_shutdown "$2"
  ' _ "$REPO_ROOT" "$WORK"
  [ "$status" -eq 0 ]
  grep -qF 'wait_for_unmount_or_source_gone(' "$WORK/anylinuxfs/src/cmd_mount.rs"
  grep -qF 'fn ntfsmac_wait_for_vm_bounded_with(' "$WORK/anylinuxfs/src/cmd_mount.rs"
}
