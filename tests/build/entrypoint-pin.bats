#!/usr/bin/env bats
# tests/build/entrypoint-pin.bats — the guest NFS start script is downloaded from one pinned commit,
# checked against a pinned sha256, and never installed empty or unverified.

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  SRC="${NTFSMAC_TEST_ANYLINUXFS_SRC:-$REPO_ROOT/vendor/src/anylinuxfs}"
  [ -f "$SRC/init-rootfs/main.go" ] || skip "anylinuxfs submodule not checked out"
  WORK="$(mktemp -d)"
  cp "$SRC/init-rootfs/main.go" "$WORK/main.go"
  LOCK="$WORK/sources.lock"
  cp "$REPO_ROOT/build/sources.lock" "$LOCK"
}

teardown() {
  if [ -n "${WORK:-}" ]; then rm -rf "$WORK"; fi
}

patch_main() {
  run bash -c 'export NTFSMAC_SOURCES_LOCK="$3"; source "$1/build/lib/lock.sh"; source "$1/cli/lib/runtime-alpine.sh"; source "$1/build/lib/patch-runtime-alpine.sh"
               runtime_alpine_load && patch_init_rootfs_runtime_alpine "$2"' _ "$REPO_ROOT" "$WORK" "$LOCK"
}

@test "sources.lock pins the entrypoint to a full commit and sha256" {
  run grep -E '^ENTRYPOINT_COMMIT=[0-9a-f]{40}$' "$REPO_ROOT/build/sources.lock"
  [ "$status" -eq 0 ]
  run grep -E '^ENTRYPOINT_SHA256=[0-9a-f]{64}$' "$REPO_ROOT/build/sources.lock"
  [ "$status" -eq 0 ]
}

@test "patched init-rootfs downloads the pinned commit and verifies it before writing" {
  patch_main
  [ "$status" -eq 0 ]
  local commit sha
  commit="$(sed -n 's/^ENTRYPOINT_COMMIT=//p' "$LOCK")"
  sha="$(sed -n 's/^ENTRYPOINT_SHA256=//p' "$LOCK")"
  grep -qF "docker-nfs-server/$commit/entrypoint.sh" "$WORK/main.go"
  grep -qF "const entrypointScriptSHA256 = \"$sha\"" "$WORK/main.go"
  run ! grep -q 'refs/heads/develop' "$WORK/main.go"
  # fail closed: a bad status returns a real error, and the file is written only after the hash check
  grep -q 'err = fmt.Errorf("failed to download entrypoint.sh, status code' "$WORK/main.go"
  local check write
  check="$(grep -n 'hex.EncodeToString(sum\[:\]) != entrypointScriptSHA256' "$WORK/main.go" | cut -d: -f1)"
  write="$(grep -n 'os.WriteFile(entrypointScriptPath, body, 0755)' "$WORK/main.go" | cut -d: -f1)"
  [ -n "$check" ] && [ -n "$write" ] && [ "$check" -lt "$write" ]
  run ! grep -q 'os.OpenFile(entrypointScriptPath' "$WORK/main.go"
  if command -v gofmt >/dev/null; then
    run gofmt -l -e "$WORK/main.go"
    [ -z "$output" ]
  fi
}

@test "a malformed pin is a hard stop and leaves main.go untouched" {
  sed -i '' 's/^ENTRYPOINT_SHA256=.*/ENTRYPOINT_SHA256=not-a-hash/' "$LOCK"
  patch_main
  [ "$status" -ne 0 ]
  [[ "$output" == *"HARD-STOP"* ]] || false
  cmp -s "$SRC/init-rootfs/main.go" "$WORK/main.go"
}

@test "upstream drift in the download function is a hard stop" {
  sed -i '' 's|refs/heads/develop/entrypoint.sh|refs/heads/main/entrypoint.sh|' "$WORK/main.go"
  patch_main
  [ "$status" -ne 0 ]
  [[ "$output" == *"downloadEntrypointScript drifted"* ]] || false
}
