#!/usr/bin/env bats
# tests/build/guest-packages.bats — T13 follow-up: the guest setup script upgrades the base image's
# own packages (musl, busybox, zlib, libcrypto3, ...) before adding ntfsmac's, so a fresh rootfs
# isn't stuck at the pinned image's package versions. Runs the real patch on upstream's main.go.

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  SRC="${NTFSMAC_TEST_ANYLINUXFS_SRC:-$REPO_ROOT/vendor/src/anylinuxfs}"
  [ -f "$SRC/init-rootfs/main.go" ] || skip "anylinuxfs submodule not checked out"
  WORK="$(mktemp -d)"
  cp "$SRC/init-rootfs/main.go" "$WORK/main.go"
}

teardown() {
  if [ -n "${WORK:-}" ]; then rm -rf "$WORK"; fi
}

@test "patched vm-setup.sh upgrades installed packages, failing closed, before apk add" {
  run bash -c 'source "$1/build/lib/lock.sh"; source "$1/cli/lib/runtime-alpine.sh"; source "$1/build/lib/patch-runtime-alpine.sh"
               runtime_alpine_load && patch_init_rootfs_runtime_alpine "$2"' _ "$REPO_ROOT" "$WORK"
  [ "$status" -eq 0 ]
  run grep -n -e '^apk --update --no-cache upgrade || exit 1$' -e '^ntfsmac_add() { apk --update --no-cache add %s; }$' "$WORK/main.go"
  [ "$status" -eq 0 ]
  [ "${#lines[@]}" -eq 2 ]
  [[ "${lines[0]}" == *"upgrade || exit 1" ]] || false
  [[ "${lines[1]}" == *"add %s; }" ]] || false
  [ "$(( ${lines[1]%%:*} - ${lines[0]%%:*} ))" -eq 1 ]
}

@test "patched vm-setup.sh sets PATH before any apk call, so apk can re-exec itself after a self-upgrade" {
  # vmrunner-sys boots the setup script with an empty environment. apk re-executes itself with
  # execvp("apk") after upgrading apk-tools, and musl's default PATH has no /sbin, so without this
  # the first boot fails with "PANIC! Failed to re-execute new apk-tools!".
  run bash -c 'source "$1/build/lib/lock.sh"; source "$1/cli/lib/runtime-alpine.sh"; source "$1/build/lib/patch-runtime-alpine.sh"
               runtime_alpine_load && patch_init_rootfs_runtime_alpine "$2"' _ "$REPO_ROOT" "$WORK"
  [ "$status" -eq 0 ]
  local path_line first_apk
  path_line="$(grep -n '^export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin$' "$WORK/main.go" | cut -d: -f1)"
  [ -n "$path_line" ]
  [ "$(grep -c '^export PATH=' "$WORK/main.go")" -eq 1 ]
  first_apk="$(grep -n '^ *apk ' "$WORK/main.go" | head -n 1 | cut -d: -f1)"
  [ "$path_line" -lt "$first_apk" ]
  # it is inside the generated script, right after the shebang block
  [ "$(sed -n "$((path_line - 2))p" "$WORK/main.go")" = '	vmSetupScriptContent := fmt.Sprintf(`#!/bin/sh' ]
}
