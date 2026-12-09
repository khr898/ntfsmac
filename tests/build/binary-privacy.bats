#!/usr/bin/env bats
# tests/build/binary-privacy.bats — shipped binaries are stripped and embed no build-machine paths
# (the builder's $HOME carries their username). Static checks always run; the artifact scan runs
# on whatever binaries the last build left in vendor/bin.

setup() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
}

@test "Go builds use -trimpath and drop symbol tables" {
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
  for bin in anylinuxfs vmproxy init-rootfs; do
    [ -f "$REPO_ROOT/vendor/bin/$bin" ] || continue
    found=1
    if strings "$REPO_ROOT/vendor/bin/$bin" | grep -qE "^/Users/|/Users/[^/]+/"; then
      echo "$bin embeds a /Users/ path"
      false
    fi
  done
  [ "$found" -eq 1 ] || skip "no built binaries in vendor/bin"
}

@test "init-rootfs's Rust staticlib (vmrunner-sys) remaps HOME and the build directory too" {
  run grep -E 'cargo build --release --no-default-features --config "\$\(vmrunner_release_config\)"' "$REPO_ROOT/build/init-rootfs.sh"
  [ "$status" -eq 0 ]
  run bash -c 'eval "$(sed -n "/^vmrunner_release_config()/,/^}/p" "$1/build/init-rootfs.sh")"
               HOME=/Users/someone CACHE_DIR=/tmp/cache vmrunner_release_config' _ "$REPO_ROOT"
  [ "$status" -eq 0 ]
  [ "$output" = 'target.aarch64-apple-darwin.rustflags=["--remap-path-prefix=/Users/someone=~","--remap-path-prefix=/tmp/cache=/build"]' ]
}

# macOS's $TMPDIR is /var/folders/..., a symlink into /private/var/folders/...; rustc records the
# resolved path, so a remap of only the unresolved spelling leaves the builder's temp dir in panics.
@test "both remap configs also remap the build directory's resolved path when it differs" {
  local real="$BATS_TEST_TMPDIR/real" link="$BATS_TEST_TMPDIR/link"
  mkdir -p "$real"
  ln -s "$real" "$link"
  real="$(cd "$real" && pwd -P)"
  run bash -c 'eval "$(sed -n "/^rust_release_config()/,/^}/p" "$1/build/build-all.sh")"
               HOME=/Users/someone CACHE_DIR="$2" rust_release_config aarch64-unknown-linux-musl' _ "$REPO_ROOT" "$link"
  [ "$status" -eq 0 ]
  [ "$output" = "target.aarch64-unknown-linux-musl.rustflags=[\"--remap-path-prefix=/Users/someone=~\",\"--remap-path-prefix=$link=/build\",\"--remap-path-prefix=$real=/build\"]" ]
  run bash -c 'eval "$(sed -n "/^vmrunner_release_config()/,/^}/p" "$1/build/init-rootfs.sh")"
               HOME=/Users/someone CACHE_DIR="$2" vmrunner_release_config' _ "$REPO_ROOT" "$link"
  [ "$status" -eq 0 ]
  [ "$output" = "target.aarch64-apple-darwin.rustflags=[\"--remap-path-prefix=/Users/someone=~\",\"--remap-path-prefix=$link=/build\",\"--remap-path-prefix=$real=/build\"]" ]
}

@test "built binaries in vendor/bin embed no macOS temp-directory paths" {
  local found=0 bin
  for bin in anylinuxfs vmproxy init-rootfs; do
    [ -f "$REPO_ROOT/vendor/bin/$bin" ] || continue
    found=1
    if strings "$REPO_ROOT/vendor/bin/$bin" | grep -qE "/var/folders/"; then
      echo "$bin embeds a /var/folders/ path"
      false
    fi
  done
  [ "$found" -eq 1 ] || skip "no built binaries in vendor/bin"
}
