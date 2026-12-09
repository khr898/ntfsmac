#!/usr/bin/env bats
# The helper lists drives for the app through cli/lib/list-for-app.sh. Regression: it used to run
# anylinuxfs against a root-owned state folder; anylinuxfs sets its guest up as the user, so that
# failed with "permission denied" and the app never listed any drive. Listing now uses the same
# guest a mount uses (the user's ntfsmac-app folder), prepared offline from the bundled guest.

setup() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  TEST_HOME="$(mktemp -d)"
  LOCK_FIXTURE="$(mktemp)"
  cp "$REPO_ROOT/build/sources.lock" "$LOCK_FIXTURE"
  export NTFSMAC_SOURCES_LOCK="$LOCK_FIXTURE"
  source "$REPO_ROOT/build/lib/lock.sh"
  source "$REPO_ROOT/cli/lib/runtime-alpine.sh"
  runtime_alpine_load
  unset NTFSMAC_PROFILE_DIR NTFSMAC_LOG_DIR
  export NTFSMAC_PRODUCT=app
  export NTFSMAC_RUNTIME_HOME_OVERRIDE="$TEST_HOME"
  export NTFSMAC_UPSTREAM_ANYLINUXFS_CELLARS="$TEST_HOME/no-such-cellar"
  PROFILE="$TEST_HOME/Library/Application Support/ntfsmac-app"

  FAKE="$TEST_HOME/fake-anylinuxfs"
  cat > "$FAKE" <<'EOF'
#!/bin/bash
echo "PROFILE=$NTFSMAC_PROFILE_DIR"
echo "ARGS=$*"
echo "   4:       Microsoft Basic Data Media                   224.2 GB   disk10s4"
EOF
  chmod +x "$FAKE"
  export NTFSMAC_ANYLINUXFS_BIN="$FAKE"
  # No VM is running for these tests, whatever this Mac is doing (a real mount makes the runtime
  # keep superseded guests until it ends).
  mkdir -p "$TEST_HOME/stubs"
  printf '#!/bin/sh\nexit 1\n' > "$TEST_HOME/stubs/pgrep"
  chmod +x "$TEST_HOME/stubs/pgrep"
  export PATH="$TEST_HOME/stubs:$PATH"
  SCRIPT="$REPO_ROOT/cli/lib/list-for-app.sh"
}

teardown() {
  rm -rf "$TEST_HOME"
  rm -f "$LOCK_FIXTURE"
}

make_guest_archive() {
  local src="$TEST_HOME/guest-src" dir="$TEST_HOME/shipped"
  mkdir -p "$src/rootfs/bin" "$src/rootfs/usr/sbin" "$src/rootfs/usr/local/bin" "$src/rootfs/etc" "$dir"
  printf '%s' "$ALPINE_RUNTIME_VERSION" > "$src/rootfs.ver"
  : > "$src/rootfs/bin/bash"; : > "$src/rootfs/usr/sbin/rpc.nfsd"
  : > "$src/rootfs/usr/local/bin/entrypoint.sh"; : > "$src/rootfs/vmproxy"
  printf 'rpc_pipefs\nnfsd\n' > "$src/rootfs/etc/fstab"
  /usr/bin/tar -c --xz -f "$dir/guest.tar.xz" -C "$src" ./rootfs.ver ./rootfs
  printf 'GUEST_ARCHIVE=guest.tar.xz\nGUEST_ARCHIVE_SHA256=%s\nGUEST_RUNTIME_VERSION=%s\n' \
    "$(shasum -a 256 "$dir/guest.tar.xz" | cut -d' ' -f1)" "$ALPINE_RUNTIME_VERSION" > "$dir/guest.lock"
  export NTFSMAC_GUEST_ARCHIVE_DIR="$dir"
}

@test "list-for-app: a first listing prepares the bundled guest offline, then lists through it" {
  make_guest_archive
  run "$SCRIPT" --microsoft
  [ "$status" -eq 0 ]
  [[ "$output" == *"PROFILE=$PROFILE"* ]] || false
  [[ "$output" == *"ARGS=list --microsoft"* ]] || false
  [[ "$output" == *"disk10s4"* ]] || false
  [ "$(runtime_alpine_cache_state "$TEST_HOME")" = "initialized" ]
}

@test "list-for-app: a half-built guest (left by a cut-off setup) is set aside and replaced" {
  make_guest_archive
  mkdir -p "$(runtime_alpine_cache_path "$TEST_HOME")/oci"
  run "$SCRIPT" --linux
  [ "$status" -eq 0 ]
  [[ "$output" == *"ARGS=list --linux"* ]] || false
  [ "$(runtime_alpine_cache_state "$TEST_HOME")" = "initialized" ]
}

@test "list-for-app: a ready guest is reused without unpacking anything" {
  make_guest_archive
  "$SCRIPT" --microsoft >/dev/null
  rm -rf "$NTFSMAC_GUEST_ARCHIVE_DIR"
  run "$SCRIPT" --microsoft
  [ "$status" -eq 0 ]
  [[ "$output" == *"disk10s4"* ]] || false
}

@test "list-for-app: never uses a root-owned or ~/.anylinuxfs state folder" {
  make_guest_archive
  run "$SCRIPT" --microsoft
  [[ "$output" != *"runtime/var"* ]] || false
  [[ "$output" != *".anylinuxfs"* ]] || false
  [ ! -e "$TEST_HOME/.anylinuxfs" ]
}

@test "list-for-app: --prepare readies the guest without listing" {
  make_guest_archive
  run "$SCRIPT" --prepare
  [ "$status" -eq 0 ]
  [[ "$output" != *"ARGS="* ]] || false
  [ "$(runtime_alpine_cache_state "$TEST_HOME")" = "initialized" ]
}

@test "list-for-app: only --prepare and the two family filters are accepted" {
  for args in "" "--all" "--microsoft --linux" "mount disk4"; do
    run "$SCRIPT" $args
    [ "$status" -eq 2 ]
  done
}

@test "list-for-app: a broken bundled guest fails without listing" {
  make_guest_archive
  printf 'x' >> "$NTFSMAC_GUEST_ARCHIVE_DIR/guest.tar.xz"
  run "$SCRIPT" --microsoft
  [ "$status" -ne 0 ]
  [[ "$output" != *"ARGS="* ]] || false
}

# The guest token: rootfs.ver must equal this build's ALPINE_RUNTIME_VERSION
# ("ntfsmac-alpine-v2|tag|digest|anylinuxfs commit|guest profile"). anylinuxfs makes the same
# exact check before booting a guest (vm_image.rs). A complete guest carrying any other token
# (upstream anylinuxfs, an older ntfsmac) is never listed through: it is set aside, ours is
# unpacked and verified in its place, then the set-aside copy is cleaned up.
@test "list-for-app: a guest without this build's token is set aside, never used" {
  make_guest_archive
  local base
  base="$(runtime_alpine_cache_path "$TEST_HOME")"
  mkdir -p "$base/rootfs/bin" "$base/rootfs/usr/sbin" "$base/rootfs/usr/local/bin" "$base/rootfs/etc"
  : > "$base/rootfs/bin/bash"; : > "$base/rootfs/usr/sbin/rpc.nfsd"
  : > "$base/rootfs/usr/local/bin/entrypoint.sh"; : > "$base/rootfs/vmproxy"
  printf 'rpc_pipefs\nnfsd\n' > "$base/rootfs/etc/fstab"
  printf 'foreign-guest-token' > "$base/rootfs.ver"
  : > "$base/rootfs/foreign-file"

  run "$SCRIPT" --microsoft
  [ "$status" -eq 0 ]
  [[ "$output" == *"disk10s4"* ]] || false
  [ "$(tr -d '\r\n' < "$base/rootfs.ver")" = "$ALPINE_RUNTIME_VERSION" ]
  [ ! -e "$base/rootfs/foreign-file" ]
  [ -z "$(grep -rl foreign-guest-token "$PROFILE" 2>/dev/null)" ]
}

@test "list-for-app: an old ~/.anylinuxfs guest is never used, even with a matching token" {
  make_guest_archive
  mkdir -p "$TEST_HOME/.anylinuxfs/$ALPINE_RUNTIME_BASE_DIR/rootfs"
  printf '%s' "$ALPINE_RUNTIME_VERSION" > "$TEST_HOME/.anylinuxfs/$ALPINE_RUNTIME_BASE_DIR/rootfs.ver"
  run "$SCRIPT" --microsoft
  [ "$status" -eq 0 ]
  [[ "$output" == *"PROFILE=$PROFILE"* ]] || false
  [ "$(runtime_alpine_cache_state "$TEST_HOME")" = "initialized" ]
}

# Regression: mount's BitLocker check runs `anylinuxfs list --microsoft` before the mount itself
# prepares the guest. It only pointed anylinuxfs at the product folders, so on a fresh install
# anylinuxfs found no guest and started its own online setup (cut off after 20 s, half-built).
# Getting the product folders ready now readies the bundled guest first, offline.
@test "mount's BitLocker check readies the bundled guest before anylinuxfs runs" {
  make_guest_archive
  run bash -c 'source "$1/cli/lib/list-drives.sh"; use_product_dirs_for_anylinuxfs && echo "PROFILE=$NTFSMAC_PROFILE_DIR"' _ "$REPO_ROOT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"PROFILE=$PROFILE"* ]] || false
  [ "$(runtime_alpine_cache_state "$TEST_HOME")" = "initialized" ]
}
