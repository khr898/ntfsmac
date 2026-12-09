#!/usr/bin/env bats
# T16c: build/build-guest.sh turns a first-booted guest cache into the archive every release ships,
# plus build/guest-manifest.txt (exact package versions) and build/guest.lock (archive sha256 +
# the runtime version it was built for). The real first boot needs the hypervisor and network, so
# these tests feed it a fixture cache through --from-cache; the boot itself is a [LIVE] step.

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  SCRIPT="$REPO_ROOT/build/build-guest.sh"
  WORK="$(mktemp -d "${BATS_TMPDIR:-${TMPDIR:-/tmp}}/build-guest.XXXXXX")"
  OUT="$WORK/out"
  # shellcheck source=../../build/lib/lock.sh
  source "$REPO_ROOT/build/lib/lock.sh"
  # shellcheck source=../../cli/lib/runtime-alpine.sh
  source "$REPO_ROOT/cli/lib/runtime-alpine.sh"
  runtime_alpine_load
  CACHE="$WORK/$ALPINE_RUNTIME_BASE_DIR"
  make_cache
}

teardown() {
  if [ -n "${WORK:-}" ]; then rm -rf "$WORK"; fi
}

make_cache() {
  local r="$CACHE/rootfs"
  mkdir -p "$r/bin" "$r/usr/sbin" "$r/usr/local/bin" "$r/etc" "$r/lib/apk/db" "$CACHE/oci/blobs"
  printf '%s' "$ALPINE_RUNTIME_VERSION" > "$CACHE/rootfs.ver"
  printf 'shell\n' > "$r/bin/bash"
  ln "$r/bin/bash" "$r/bin/bash-hardlink"
  ln -s bash "$r/bin/sh"
  : > "$r/usr/sbin/rpc.nfsd"; : > "$r/usr/local/bin/entrypoint.sh"; : > "$r/vmproxy"
  printf 'rpc_pipefs\nnfsd\n' > "$r/etc/fstab"
  printf 'layer' > "$CACHE/oci/blobs/x"
  xattr -w user.containers.override_stat "0:0:0100755" "$r/bin/bash"
  xattr -sw user.containers.override_stat "0:0:0120777" "$r/bin/sh"
  xattr -w com.apple.quarantine "0083;00000000;test;" "$r/usr/sbin/rpc.nfsd"
  cat > "$r/lib/apk/db/installed" <<'EOF'
C:Q1abc=
P:ntfs-3g
V:2026.2.25-r0
A:aarch64
o:ntfs-3g

C:Q1def=
P:bash
V:5.3.3-r1
A:aarch64
o:bash

EOF
}

build() {
  run "$SCRIPT" --from-cache "$CACHE" --out "$OUT" --lock "$WORK/guest.lock" --manifest "$WORK/guest-manifest.txt" --skip-verify-trim
}

@test "build-guest: archives the guest without the OCI layers and records its sha256 and runtime version" {
  build
  [ "$status" -eq 0 ]
  [ -f "$OUT/guest.tar.xz" ]
  ! tar -tf "$OUT/guest.tar.xz" | grep -q '^\./oci'
  tar -tf "$OUT/guest.tar.xz" | grep -qx './rootfs.ver'
  local sum
  sum="$(shasum -a 256 "$OUT/guest.tar.xz" | cut -d' ' -f1)"
  grep -qx "GUEST_ARCHIVE_SHA256=$sum" "$WORK/guest.lock"
  grep -qxF "GUEST_RUNTIME_VERSION=$ALPINE_RUNTIME_VERSION" "$WORK/guest.lock"
  grep -qx "GUEST_ARCHIVE=guest.tar.xz" "$WORK/guest.lock"
}

@test "build-guest: xattrs, hardlinks and symlinks survive the round trip; host quarantine does not" {
  build
  [ "$status" -eq 0 ]
  mkdir "$WORK/x"
  tar -x --xattrs -f "$OUT/guest.tar.xz" -C "$WORK/x"
  [ "$(xattr -p user.containers.override_stat "$WORK/x/rootfs/bin/bash")" = "0:0:0100755" ]
  [ "$(xattr -sp user.containers.override_stat "$WORK/x/rootfs/bin/sh")" = "0:0:0120777" ]
  [ -L "$WORK/x/rootfs/bin/sh" ]
  [ "$(stat -f %i "$WORK/x/rootfs/bin/bash")" = "$(stat -f %i "$WORK/x/rootfs/bin/bash-hardlink")" ]
  ! xattr -p com.apple.quarantine "$WORK/x/rootfs/usr/sbin/rpc.nfsd" 2>/dev/null
}

@test "build-guest: no macOS attribute reaches the archive, even ones the OS won't let us delete" {
  # macOS re-adds com.apple.provenance to files a tracked process writes, so stripping on disk
  # can't work; the archive stream must drop every com.apple.* attribute instead.
  xattr -w com.apple.metadata:kMDItemWhereFroms "https://example.invalid/from" "$CACHE/rootfs/etc/fstab"
  build
  [ "$status" -eq 0 ]
  ! /usr/bin/tar -cf - @"$OUT/guest.tar.xz" | grep -aq 'com\.apple\.' || false
  /usr/bin/tar -cf - @"$OUT/guest.tar.xz" | grep -aq 'user\.containers\.override_stat'
}

@test "build-guest: the manifest lists every installed package as name-version, sorted" {
  build
  [ "$status" -eq 0 ]
  run grep -v '^#' "$WORK/guest-manifest.txt"
  [ "${lines[0]}" = "bash-5.3.3-r1 origin=bash" ]
  [ "${lines[1]}" = "ntfs-3g-2026.2.25-r0 origin=ntfs-3g" ]
  grep -qF "# runtime: $ALPINE_RUNTIME_VERSION" "$WORK/guest-manifest.txt"
}

@test "build-guest: a cache built for another runtime version is a HARD-STOP" {
  printf 'ntfsmac-alpine-v2|other' > "$CACHE/rootfs.ver"
  build
  [ "$status" -ne 0 ]
  [[ "$output" == *"HARD-STOP"* ]] || false
  [ ! -e "$OUT/guest.tar.xz" ]
}

@test "build-guest: an incomplete cache is a HARD-STOP" {
  rm "$CACHE/rootfs/usr/sbin/rpc.nfsd"
  build
  [ "$status" -ne 0 ]
  [[ "$output" == *"HARD-STOP"* ]] || false
}

@test "build-guest: verify-trim runs on the guest unless explicitly skipped" {
  grep -qF 'tests/live/verify-trim.sh" --rootfs' "$SCRIPT"
  run "$SCRIPT" --from-cache "$CACHE" --out "$OUT" --lock "$WORK/guest.lock" --manifest "$WORK/guest-manifest.txt"
  [ "$status" -ne 0 ]
  [[ "$output" == *"verify-trim"* ]] || false
}

@test "build-guest: the real build boots a fresh guest through the installed tree with the profile env" {
  grep -qF 'NTFSMAC_SKIP_RUNTIME_INIT=1' "$SCRIPT"
  grep -qE 'NTFSMAC_PROFILE_DIR=.*anylinuxfs.* init' "$SCRIPT"
}

@test "build-guest: logs, caches and tmp are emptied, and every entry gets one fixed time and root owner" {
  mkdir -p "$CACHE/rootfs/var/log" "$CACHE/rootfs/var/cache/apk" "$CACHE/rootfs/tmp"
  printf 'Running apk at 2026-12-08 11:04:36\n' > "$CACHE/rootfs/var/log/apk.log"
  : > "$CACHE/rootfs/var/cache/apk/APKINDEX.tar.gz"
  : > "$CACHE/rootfs/tmp/scratch"
  build
  [ "$status" -eq 0 ]
  local listing
  listing="$(tar -tf "$OUT/guest.tar.xz")"
  grep -qx './rootfs/var/log/' <<<"$listing"
  ! grep -q '^\./rootfs/var/log/.' <<<"$listing" || false
  ! grep -q '^\./rootfs/var/cache/apk/.' <<<"$listing" || false
  ! grep -q '^\./rootfs/tmp/.' <<<"$listing" || false
  # Header owner is root, never this Mac's user (unpacking runs as the user, so it is never applied).
  ! tar -tvf "$OUT/guest.tar.xz" | grep -qF " $(id -un) " || false
  [ "$(tar -tvf "$OUT/guest.tar.xz" | awk '{print $3, $4}' | sort -u)" = "root root" ]
  mkdir "$WORK/x"
  tar -x --xattrs -f "$OUT/guest.tar.xz" -C "$WORK/x"
  [ "$(find "$WORK/x" -mindepth 1 -exec stat -f %m {} + | sort -u)" = "946684800" ]
}

@test "build-guest: two builds of the same guest produce the same archive" {
  build
  [ "$status" -eq 0 ]
  local first
  first="$(shasum -a 256 "$OUT/guest.tar.xz" | cut -d' ' -f1)"
  touch "$CACHE/rootfs/etc/fstab"
  build
  [ "$status" -eq 0 ]
  [ "$(shasum -a 256 "$OUT/guest.tar.xz" | cut -d' ' -f1)" = "$first" ]
}

@test "build-guest: a guest holding this Mac's home path is a HARD-STOP" {
  printf 'cache=%s/Library\n' "$HOME" > "$CACHE/rootfs/etc/leak.conf"
  build
  [ "$status" -ne 0 ]
  [[ "$output" == *"HARD-STOP"* ]] || false
  [[ "$output" == *"/etc/leak.conf"* ]] || false
  [ ! -e "$OUT/guest.tar.xz" ]
  [ ! -e "$WORK/guest.lock" ]
}

@test "build-guest: a guest holding this Mac's user name is a HARD-STOP" {
  printf 'owner=%s\n' "$(id -un)" > "$CACHE/rootfs/etc/leak.conf"
  build
  [ "$status" -ne 0 ]
  [[ "$output" == *"HARD-STOP"* ]] || false
  [ ! -e "$OUT/guest.tar.xz" ]
}

@test "build-guest: a guest holding a macOS temp-directory path (a build path in a binary) is a HARD-STOP" {
  printf 'panic at /private/var/folders/xy/abc123/T/ntfsmac-build/src/lib.rs\n' > "$CACHE/rootfs/etc/leak.bin"
  build
  [ "$status" -ne 0 ]
  [[ "$output" == *"HARD-STOP"* ]] || false
  [ ! -e "$OUT/guest.tar.xz" ]
}

@test "build-guest: a guest holding a URL with a password is a HARD-STOP" {
  printf 'export https_proxy=http://alice:s3cret@proxy.example:3128\n' > "$CACHE/rootfs/etc/profile.local"
  build
  [ "$status" -ne 0 ]
  [[ "$output" == *"HARD-STOP"* ]] || false
  [[ "$output" != *"s3cret"* ]] || false
  [ ! -e "$OUT/guest.tar.xz" ]
}

@test "build-guest: empty virtual packages (the python3 placeholder) are left out of the manifest" {
  cat >> "$CACHE/rootfs/lib/apk/db/installed" <<'DB'
C:Q1sTXLls0G6rIex2QjqPe/JZYgJow=
P:python3
V:20261208.194019
A:noarch
S:0
I:0
T:virtual meta package
U:
L:

DB
  build
  [ "$status" -eq 0 ]
  ! grep -q '^python3' "$WORK/guest-manifest.txt" || false
  grep -q '^bash-5.3.3-r1 ' "$WORK/guest-manifest.txt"
}
