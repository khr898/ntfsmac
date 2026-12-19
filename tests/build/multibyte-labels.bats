#!/usr/bin/env bats
# Regression tests for build/lib/patch-multibyte-labels.sh (host-side anylinuxfs
# scratch patch preventing UTF-8 char-boundary panics in `trunc_with_ellipsis`).
# Host-side only: never mutates the pinned submodule, boots a VM, or touches a disk.

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  SRC="${NTFSMAC_TEST_ANYLINUXFS_SRC:-$REPO_ROOT/vendor/src/anylinuxfs}"
  [ -f "$SRC/anylinuxfs/src/diskutil/mod.rs" ] || skip "anylinuxfs submodule not checked out"
  WORK="$BATS_TEST_TMPDIR/构建 缓存"
  mkdir -p "$WORK/anylinuxfs"
  cp -R "$SRC/anylinuxfs/src" "$WORK/anylinuxfs/src"
}

patch_copy() {
  run bash -c 'source "$1/build/lib/patch-multibyte-labels.sh"; patch_anylinuxfs_multibyte_labels "$2"' _ "$REPO_ROOT" "$WORK"
}

@test "multibyte labels: replaces byte-indexed truncation and adds darwin regression tests" {
  patch_copy
  [ "$status" -eq 0 ]
  local mod="$WORK/anylinuxfs/src/diskutil/mod.rs"
  local darwin="$WORK/anylinuxfs/src/diskutil/darwin.rs"
  grep -qF 'if s.chars().count() <= max_len {' "$mod"
  ! grep -qF '&s[..max_len - 3]' "$mod"
  grep -qF 'mod ntfsmac_multibyte_label_tests' "$mod"
  grep -qF 'mod ntfsmac_multibyte_label_darwin_tests' "$darwin"
  ! grep -qF 'ntfsmac-multibyte-labels:begin' "$SRC/anylinuxfs/src/diskutil/mod.rs"
  ! grep -qF 'ntfsmac-multibyte-labels:begin' "$SRC/anylinuxfs/src/diskutil/darwin.rs"
}

@test "multibyte labels: patching twice is an idempotent no-op" {
  patch_copy
  [ "$status" -eq 0 ]
  cp "$WORK/anylinuxfs/src/diskutil/mod.rs" "$WORK/mod.once.rs"
  cp "$WORK/anylinuxfs/src/diskutil/darwin.rs" "$WORK/darwin.once.rs"
  patch_copy
  [ "$status" -eq 0 ]
  cmp -s "$WORK/mod.once.rs" "$WORK/anylinuxfs/src/diskutil/mod.rs"
  cmp -s "$WORK/darwin.once.rs" "$WORK/anylinuxfs/src/diskutil/darwin.rs"
}

@test "multibyte labels: a drifted trunc_with_ellipsis or augment_line marker is an atomic HARD-STOP" {
  sed -i '' 's/if s.len() > max_len/if s.len() >= max_len/' "$WORK/anylinuxfs/src/diskutil/mod.rs"
  patch_copy
  [ "$status" -ne 0 ]
  [[ "$output" == *"HARD-STOP"* ]] || false
  cmp -s "$WORK/anylinuxfs/src/diskutil/darwin.rs" "$SRC/anylinuxfs/src/diskutil/darwin.rs"

  # Restore mod.rs and drift darwin.rs instead: mod.rs must remain untouched too.
  cp "$SRC/anylinuxfs/src/diskutil/mod.rs" "$WORK/anylinuxfs/src/diskutil/mod.rs"
  sed -i '' 's/pub(super) fn augment_line(/pub(super) fn augment_row(/' "$WORK/anylinuxfs/src/diskutil/darwin.rs"
  patch_copy
  [ "$status" -ne 0 ]
  [[ "$output" == *"HARD-STOP"* ]] || false
  cmp -s "$WORK/anylinuxfs/src/diskutil/mod.rs" "$SRC/anylinuxfs/src/diskutil/mod.rs"
}

@test "multibyte labels: refuses a git checkout, symlinked source tree, or partial patch state" {
  mkdir -p "$WORK/.git"
  patch_copy
  [ "$status" -ne 0 ]
  [[ "$output" == *"HARD-STOP"* ]] || false
  rmdir "$WORK/.git"

  local link_work="$BATS_TEST_TMPDIR/symlink-cache"
  mkdir -p "$link_work/anylinuxfs"
  ln -s "$WORK/anylinuxfs/src" "$link_work/anylinuxfs/src"
  run bash -c 'source "$1/build/lib/patch-multibyte-labels.sh"; patch_anylinuxfs_multibyte_labels "$2"' _ "$REPO_ROOT" "$link_work"
  [ "$status" -ne 0 ]
  [[ "$output" == *"HARD-STOP"* ]] || false

  # Partial patch (only mod.rs carries the marker) fails closed rather than silently skipping.
  patch_copy
  [ "$status" -eq 0 ]
  cp "$SRC/anylinuxfs/src/diskutil/darwin.rs" "$WORK/anylinuxfs/src/diskutil/darwin.rs"
  patch_copy
  [ "$status" -ne 0 ]
  [[ "$output" == *"HARD-STOP"* ]] || false
}

@test "multibyte labels: trunc_with_ellipsis handles multibyte boundaries and small widths (rustc unit tests)" {
  command -v rustc >/dev/null || skip "rustc not installed"
  patch_copy
  [ "$status" -eq 0 ]
  sed -n '/^\/\/ ntfsmac-multibyte-labels:begin$/,/^\/\/ ntfsmac-multibyte-labels:end$/p' \
    "$WORK/anylinuxfs/src/diskutil/mod.rs" \
    | sed 's/^pub(super) //' > "$WORK/trunc.rs"
  [ "$(wc -l < "$WORK/trunc.rs")" -gt 10 ]
  run rustc --edition 2024 --test -o "$WORK/trunc-test" "$WORK/trunc.rs"
  [ "$status" -eq 0 ]
  run "$WORK/trunc-test"
  [ "$status" -eq 0 ]
  [[ "$output" == *"test result: ok"* ]] || false
}

@test "multibyte labels: composes with existing host patches, wired in build-all.sh, and excluded from guest-profile" {
  grep -qF 'source "$SCRIPT_DIR/lib/patch-multibyte-labels.sh"' "$REPO_ROOT/build/build-all.sh"
  grep -qE '^  patch_anylinuxfs_multibyte_labels "\$CACHE_DIR" \|\| return 1' "$REPO_ROOT/build/build-all.sh"
  ! grep -qF 'patch-multibyte-labels.sh' "$REPO_ROOT/build/lib/guest-profile.sh"

  run bash -c '
    source "$1/build/lib/patch-unplug-watch.sh"
    source "$1/build/lib/patch-profile-dir.sh"
    source "$1/build/lib/patch-multibyte-labels.sh"
    patch_anylinuxfs_unplug_watch "$2"
    patch_anylinuxfs_profile_dir "$2"
    patch_anylinuxfs_multibyte_labels "$2"
  ' _ "$REPO_ROOT" "$WORK"
  [ "$status" -eq 0 ]
  grep -qF 'wait_for_unmount_or_source_gone(' "$WORK/anylinuxfs/src/diskutil/darwin.rs"
  grep -qF 'mod ntfsmac_multibyte_label_darwin_tests' "$WORK/anylinuxfs/src/diskutil/darwin.rs"
}
