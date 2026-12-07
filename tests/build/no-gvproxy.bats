#!/usr/bin/env bats
# tests/build/no-gvproxy.bats — gvproxy is neither built nor shipped. Every ntfsmac mount passes
# `--net-helper vmnet` (cli/lib/nfs-mount.sh) and the first-boot guest setup uses libkrun TSI, so
# anylinuxfs never starts gvproxy. Stale copies left by older builds or installs are removed.

setup() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  WORK="$(mktemp -d)"
}

teardown() {
  rm -rf "$WORK"
}

@test "no gvproxy build script, pin, or build-all step" {
  [ ! -e "$REPO_ROOT/build/build-gvproxy.sh" ]
  run grep -E '^GVPROXY_' "$REPO_ROOT/build/sources.lock"
  [ "$status" -ne 0 ]
  run grep -F 'build-gvproxy' "$REPO_ROOT/build/build-all.sh"
  [ "$status" -ne 0 ]
}

@test "build-all removes a gvproxy an older build left in vendor/bin" {
  run grep -F 'rm -f "$REPO_ROOT/vendor/bin/gvproxy"' "$REPO_ROOT/build/build-all.sh"
  [ "$status" -eq 0 ]
}

@test "signing, signature and vendor checks no longer list gvproxy" {
  run grep -n 'gvproxy' "$REPO_ROOT/build/sign.sh" "$REPO_ROOT/build/verify-signature.sh" "$REPO_ROOT/build/verify-vendor.sh"
  [ "$status" -ne 0 ]
}

@test "install ships no gvproxy and removes one an older install left" {
  mkdir -p "$WORK/repo/vendor/bin" "$WORK/repo/vendor/kernel" "$WORK/prefix/libexec"
  printf 'a\n' > "$WORK/repo/vendor/bin/anylinuxfs"
  printf 'stale\n' > "$WORK/repo/vendor/bin/gvproxy"
  printf 'old\n' > "$WORK/prefix/libexec/gvproxy"
  run bash -c 'source "$1/install.sh"; REPO_ROOT="$2"; PREFIX="$3"
               install_runtime_file() { cp "$1" "$2"; }; install_binaries' _ "$REPO_ROOT" "$WORK/repo" "$WORK/prefix"
  [ "$status" -eq 0 ]
  [ ! -e "$WORK/prefix/libexec/gvproxy" ]
}

@test "DMG staging removes gvproxy after copying vendor/bin" {
  run grep -A4 'cp "$REPO_ROOT"/vendor/bin/\*' "$REPO_ROOT/build/package-app.sh"
  [[ "$output" == *'rm -f "$cli_stage/vendor/bin/gvproxy"'* ]] || false
}
