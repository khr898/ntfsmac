#!/usr/bin/env bats
# tests/build/guest-modules.bats — default guests skip the kernel-module extraction because the
# audited libkrunfw module archive holds only ZFS; custom-package guests extract as before.

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
}

@test "the skip is tied to the audited ZFS-only module archive" {
  # Changing LIBKRUNFW_MODULES_SHA256 means a new kernel: re-read its modules.dep/modules.builtin and
  # confirm ntfsmac still needs no loadable module before updating this hash (see build/AUDIT.md).
  run grep -x 'LIBKRUNFW_MODULES_SHA256=86ed485e4e46ba265261a55e25c92ea15f6118003fcec95a8bafde8ad39f697f' "$REPO_ROOT/build/sources.lock"
  [ "$status" -eq 0 ]
}

@test "squashfs-tools is installed only on the custom-package path" {
  run grep -Fx squashfs-tools "$REPO_ROOT/build/alpine-packages.trimmed.txt"
  [ "$status" -ne 0 ]
  local src="${NTFSMAC_TEST_ANYLINUXFS_SRC:-$REPO_ROOT/vendor/src/anylinuxfs}"
  [ -f "$src/init-rootfs/main.go" ] || skip "anylinuxfs submodule not checked out"
  local work
  work="$(mktemp -d)"
  cp "$src/init-rootfs/main.go" "$work/main.go"
  bash -c 'source "$1/build/lib/lock.sh"; source "$1/cli/lib/runtime-alpine.sh"; source "$1/build/lib/patch-runtime-alpine.sh"
           runtime_alpine_load && patch_init_rootfs_runtime_alpine "$2"' _ "$REPO_ROOT" "$work" >/dev/null
  local skip_line else_line add_line unsquash_line fi_line
  skip_line="$(grep -n '^  rm -f /lib/modules.squashfs$' "$work/main.go" | cut -d: -f1)"
  else_line="$(grep -n '^else$' "$work/main.go" | cut -d: -f1)"
  add_line="$(grep -n '^apk --update --no-cache add squashfs-tools$' "$work/main.go" | cut -d: -f1)"
  unsquash_line="$(grep -n '^unsquashfs -mem 32M' "$work/main.go" | cut -d: -f1)"
  fi_line="$(grep -n '^depmod -a$' "$work/main.go" | cut -d: -f1)"
  rm -rf "$work"
  [ -n "$skip_line" ] && [ -n "$else_line" ] && [ -n "$add_line" ] && [ -n "$unsquash_line" ] && [ -n "$fi_line" ]
  [ "$skip_line" -lt "$else_line" ] && [ "$else_line" -lt "$add_line" ] && [ "$add_line" -lt "$unsquash_line" ] && [ "$unsquash_line" -lt "$fi_line" ]
}
