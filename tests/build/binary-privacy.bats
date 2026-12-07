#!/usr/bin/env bats
# tests/build/binary-privacy.bats — shipped binaries are stripped and embed no build-machine paths
# (the builder's $HOME carries their username). Static checks always run; the artifact scan runs
# on whatever binaries the last build left in vendor/bin.

setup() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
}

@test "Go builds use -trimpath and drop symbol tables" {
  run grep -E 'go build -trimpath .*-ldflags="-s -w"' "$REPO_ROOT/build/build-gvproxy.sh"
  [ "$status" -eq 0 ]
  run grep -E 'go build -trimpath .*-ldflags="-w -s"' "$REPO_ROOT/build/init-rootfs.sh"
  [ "$status" -eq 0 ]
}

@test "both shipped Rust binaries are stripped and remap build paths" {
  run grep -c 'CARGO_PROFILE_RELEASE_STRIP=symbols' "$REPO_ROOT/build/build-all.sh"
  [ "$output" -eq 2 ]
  run grep -c 'config "$(rust_release_config ' "$REPO_ROOT/build/build-all.sh"
  [ "$output" -eq 2 ]
}

@test "rust_release_config remaps HOME and the build directory as one TOML assignment" {
  run bash -c 'eval "$(sed -n "/^rust_release_config()/,/^}/p" "$1/build/build-all.sh")"
               HOME=/Users/someone CACHE_DIR=/tmp/cache rust_release_config aarch64-unknown-linux-musl' _ "$REPO_ROOT"
  [ "$status" -eq 0 ]
  [ "$output" = 'target.aarch64-unknown-linux-musl.rustflags=["--remap-path-prefix=/Users/someone=~","--remap-path-prefix=/tmp/cache=/build"]' ]
}

@test "built binaries in vendor/bin embed no home-directory paths" {
  local found=0 bin
  for bin in anylinuxfs vmproxy gvproxy init-rootfs; do
    [ -f "$REPO_ROOT/vendor/bin/$bin" ] || continue
    found=1
    if strings "$REPO_ROOT/vendor/bin/$bin" | grep -qE "^/Users/|/Users/[^/]+/"; then
      echo "$bin embeds a /Users/ path"
      false
    fi
  done
  [ "$found" -eq 1 ] || skip "no built binaries in vendor/bin"
}
