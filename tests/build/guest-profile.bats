#!/usr/bin/env bats
# tests/build/guest-profile.bats — the guest rootfs cache is keyed by a hash of the guest setup
# files, so a changed setup can never be silently skipped by reusing an old cache.

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  # shellcheck source=../../build/lib/guest-profile.sh
  source "$REPO_ROOT/build/lib/guest-profile.sh"
  WORK="$(mktemp -d)"
}

teardown() {
  if [ -n "${WORK:-}" ]; then rm -rf "$WORK"; fi
}

copy_profile_files() {
  local rel
  for rel in "${GUEST_PROFILE_FILES[@]}" build/sources.lock; do
    mkdir -p "$WORK/$(dirname "$rel")"
    cp "$REPO_ROOT/$rel" "$WORK/$rel"
  done
}

@test "runtime-alpine.sh's NTFSMAC_GUEST_PROFILE matches the guest setup files" {
  run bash -c 'source "$1/cli/lib/runtime-alpine.sh"; source "$1/build/lib/guest-profile.sh"; guest_profile_verify "$1"' _ "$REPO_ROOT"
  [ "$status" -eq 0 ]
}

@test "every profile file changes the hash" {
  copy_profile_files
  local base rel changed
  base="$(guest_profile_compute "$WORK")"
  [[ "$base" =~ ^[0-9a-f]{12}$ ]] || false
  for rel in "${GUEST_PROFILE_FILES[@]}"; do
    cp "$WORK/$rel" "$WORK/$rel.orig"
    printf '\n' >> "$WORK/$rel"
    changed="$(guest_profile_compute "$WORK")"
    [ "$changed" != "$base" ]
    mv "$WORK/$rel.orig" "$WORK/$rel"
  done
  [ "$(guest_profile_compute "$WORK")" = "$base" ]
  # a new entrypoint pin is a new guest; an unrelated pin is not
  sed -i '' 's/^ENTRYPOINT_SHA256=.*/ENTRYPOINT_SHA256=0000/' "$WORK/build/sources.lock"
  [ "$(guest_profile_compute "$WORK")" != "$base" ]
  cp "$REPO_ROOT/build/sources.lock" "$WORK/build/sources.lock"
  sed -i '' 's/^VMNET_HELPER_VERSION=.*/VMNET_HELPER_VERSION=v0.0.0/' "$WORK/build/sources.lock"
  [ "$(guest_profile_compute "$WORK")" = "$base" ]
}

@test "a missing profile file is a hard stop, not an empty hash" {
  copy_profile_files
  rm "$WORK/${GUEST_PROFILE_FILES[0]}"
  run guest_profile_compute "$WORK"
  [ "$status" -ne 0 ]
  [[ "$output" == *"HARD-STOP"* ]] || false
}

@test "a stale constant fails verification and names the value to set" {
  NTFSMAC_GUEST_PROFILE="000000000000" run guest_profile_verify "$REPO_ROOT"
  [ "$status" -ne 0 ]
  [[ "$output" == *"HARD-STOP"* ]] || false
  [[ "$output" == *"NTFSMAC_GUEST_PROFILE=\"$(guest_profile_compute "$REPO_ROOT")\""* ]] || false
}

@test "both build patches refuse to run with a stale profile" {
  local src="${NTFSMAC_TEST_ANYLINUXFS_SRC:-$REPO_ROOT/vendor/src/anylinuxfs}"
  [ -f "$src/init-rootfs/main.go" ] || skip "anylinuxfs submodule not checked out"
  cp "$src/init-rootfs/main.go" "$WORK/main.go"
  run bash -c 'source "$1/build/lib/lock.sh"; source "$1/cli/lib/runtime-alpine.sh"; source "$1/build/lib/patch-runtime-alpine.sh"
               runtime_alpine_load && NTFSMAC_GUEST_PROFILE=000000000000 && patch_init_rootfs_runtime_alpine "$2"' _ "$REPO_ROOT" "$WORK"
  [ "$status" -ne 0 ]
  [[ "$output" == *"guest setup changed"* ]] || false
  cmp -s "$src/init-rootfs/main.go" "$WORK/main.go"
  run bash -c 'source "$1/build/lib/lock.sh"; source "$1/cli/lib/runtime-alpine.sh"; source "$1/build/lib/patch-runtime-alpine.sh"
               runtime_alpine_load && NTFSMAC_GUEST_PROFILE=000000000000 && patch_anylinuxfs_runtime_alpine "$2"' _ "$REPO_ROOT" "$WORK/none"
  [ "$status" -ne 0 ]
  [[ "$output" == *"guest setup changed"* ]] || false
}
