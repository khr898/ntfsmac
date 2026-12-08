#!/usr/bin/env bats
# T18b: the anylinuxfs build copy forwards the host's NTFSMAC_NFSD_THREADS to the guest as
# NFS_SERVER_THREAD_COUNT (read by the pinned docker-nfs-server entrypoint.sh). Only 1-99 is ever
# forwarded; unset or invalid leaves the guest environment exactly as before (one thread per vCPU).

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  SRC="${NTFSMAC_TEST_ANYLINUXFS_SRC:-$REPO_ROOT/vendor/src/anylinuxfs}"
  [ -f "$SRC/anylinuxfs/src/cmd_mount.rs" ] || skip "anylinuxfs submodule not checked out"
  WORK="$(mktemp -d "${BATS_TMPDIR:-${TMPDIR:-/tmp}}/nfsd-threads.XXXXXX")"
  mkdir -p "$WORK/anylinuxfs"
  cp -R "$SRC/anylinuxfs/src" "$WORK/anylinuxfs/src"
  cp -R "$SRC/etc" "$WORK/etc"
  cp -R "$SRC/share" "$WORK/share"
}

teardown() {
  if [ -n "${WORK:-}" ]; then rm -rf "$WORK"; fi
}

patch_copy() {
  run bash -c 'source "$1/build/lib/lock.sh"; source "$1/cli/lib/runtime-alpine.sh"; source "$1/build/lib/patch-runtime-alpine.sh"
               runtime_alpine_load && patch_anylinuxfs_runtime_alpine "$2"' _ "$REPO_ROOT" "$WORK"
}

@test "nfsd threads: the patch forwards NTFSMAC_NFSD_THREADS exactly once, inside prepare_vm_environment" {
  patch_copy
  [ "$status" -eq 0 ]
  local f="$WORK/anylinuxfs/src/cmd_mount.rs"
  [ "$(grep -c 'env::var("NTFSMAC_NFSD_THREADS")' "$f")" -eq 1 ]
  [ "$(grep -c 'NFS_SERVER_THREAD_COUNT={threads}' "$f")" -eq 1 ]
  # the forward sits between the passphrase loop and the custom-action environment
  local fn fwd action
  fn="$(grep -n '^pub(crate) fn prepare_vm_environment' "$f" | cut -d: -f1)"
  fwd="$(grep -n 'env::var("NTFSMAC_NFSD_THREADS")' "$f" | cut -d: -f1)"
  action="$(grep -n 'action.prepare_environment(&mut env_vars)' "$f" | cut -d: -f1)"
  [ "$fn" -lt "$fwd" ] && [ "$fwd" -lt "$action" ]
  # pushed only when the value validated
  grep -qE '^    if let Some\(threads\) = ntfsmac_nfsd_threads\(' "$f"
}

@test "nfsd threads: no other host variable is passed through" {
  patch_copy
  [ "$status" -eq 0 ]
  local diff_out
  diff_out="$(diff "$SRC/anylinuxfs/src/cmd_mount.rs" "$WORK/anylinuxfs/src/cmd_mount.rs" | grep '^>' || true)"
  [[ "$diff_out" != *"vars_os"* ]] || false
  [ "$(grep -c 'env::var' <<< "$diff_out")" -eq 1 ]
  [ "$(grep -c 'env_vars.push' <<< "$diff_out")" -eq 1 ]
}

@test "nfsd threads: a drifted prepare_vm_environment is a HARD-STOP" {
  sed -i '' 's/action.prepare_environment(&mut env_vars)?;/action.prepare_environment(\&mut env_vars).ok();/' "$WORK/anylinuxfs/src/cmd_mount.rs"
  patch_copy
  [ "$status" -ne 0 ]
  [[ "$output" == *"HARD-STOP"* ]] || false
}

@test "nfsd threads: the validator accepts 1-99 and nothing else (rustc unit tests)" {
  command -v rustc >/dev/null || skip "rustc not installed"
  patch_copy
  [ "$status" -eq 0 ]
  sed -n '/^\/\/ ntfsmac-nfsd-threads:begin$/,/^\/\/ ntfsmac-nfsd-threads:end$/p' \
    "$WORK/anylinuxfs/src/cmd_mount.rs" > "$WORK/threads.rs"
  [ "$(wc -l < "$WORK/threads.rs")" -gt 10 ]
  run rustc --edition 2021 --test -o "$WORK/threads-test" "$WORK/threads.rs"
  [ "$status" -eq 0 ]
  run "$WORK/threads-test"
  [ "$status" -eq 0 ]
  [[ "$output" == *"test result: ok"* ]] || false
  [[ "$output" == *"passed"* ]] || false
}

@test "nfsd threads: the rust unit test covers the edges the plan names" {
  patch_copy
  [ "$status" -eq 0 ]
  local f="$WORK/anylinuxfs/src/cmd_mount.rs"
  for v in '"0"' '"100"' '"01"' '"-1"' '" 4"' '"4 "' '"x"' '""' '"1"' '"99"'; do
    grep -qF "$v" "$f"
  done
  grep -qF 'ntfsmac_nfsd_threads(None)' "$f"
}
