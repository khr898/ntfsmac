#!/usr/bin/env bats
# tests/build/kernel-image.bats — only the 16K-page kernel Image ships; the unused Image-4K from the
# pinned libkrunfw tarball is dropped at fetch, install and DMG staging.

setup() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  WORK="$(mktemp -d)"
}

teardown() {
  rm -rf "$WORK"
}

@test "fetch drops Image-4K right after extracting the pinned images tarball" {
  mkdir -p "$WORK/kernel"
  printf 'k16\n' > "$WORK/kernel/Image"
  printf 'k4\n' > "$WORK/kernel/Image-4K"
  run bash -c 'source "$1/build/fetch-prebuilt.sh"; drop_unused_kernel_images "$2"' _ "$REPO_ROOT" "$WORK/kernel"
  [ "$status" -eq 0 ]
  [ -f "$WORK/kernel/Image" ]
  [ ! -e "$WORK/kernel/Image-4K" ]
  run grep -A2 'tar xzf "$images_tmp"' "$REPO_ROOT/build/fetch-prebuilt.sh"
  [[ "$output" == *'drop_unused_kernel_images "$KERNEL_DIR"'* ]] || false
}

@test "install ships Image only and removes an Image-4K left by an older install" {
  mkdir -p "$WORK/repo/vendor/kernel" "$WORK/repo/vendor/bin" "$WORK/prefix/libexec"
  printf 'k16\n' > "$WORK/repo/vendor/kernel/Image"
  printf 'k4\n' > "$WORK/repo/vendor/kernel/Image-4K"
  printf 'old\n' > "$WORK/prefix/libexec/Image-4K"
  run bash -c 'source "$1/install.sh"; REPO_ROOT="$2"; PREFIX="$3"
               install_runtime_file() { :; }; install_binaries' _ "$REPO_ROOT" "$WORK/repo" "$WORK/prefix"
  [ "$status" -eq 0 ]
  [ -f "$WORK/prefix/libexec/Image" ]
  [ ! -e "$WORK/prefix/libexec/Image-4K" ]
}

@test "DMG staging removes Image-4K after copying vendor/kernel" {
  run grep -A2 'cp "$REPO_ROOT"/vendor/kernel/\*' "$REPO_ROOT/build/package-app.sh"
  [[ "$output" == *'rm -f "$cli_stage/vendor/kernel/Image-4K"'* ]] || false
}
