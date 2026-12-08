#!/usr/bin/env bats
# tests/cli/verify-trim.bats — the pure parts of tests/live/verify-trim.sh: prune leftovers, kept
# binaries, and the ELF DT_NEEDED resolver (on hand-built ELF64 fixtures).

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  # shellcheck source=../../tests/live/verify-trim.sh
  source "$REPO_ROOT/tests/live/verify-trim.sh"
  trim_load_lists
  ROOT="$(mktemp -d)"
}

teardown() {
  rm -rf "$ROOT"
}

# make_elf <guest path> [needed soname...] — a minimal aarch64 ELF64 with a PT_DYNAMIC segment.
make_elf() {
  local path="$1"; shift
  mkdir -p "$ROOT$(dirname "$path")"
  python3 -I - "$ROOT$path" "$@" <<'PYEOF'
import struct, sys
out, names = sys.argv[1], sys.argv[2:]
strtab = b"\0" + b"".join(n.encode() + b"\0" for n in names)
offsets, pos = [], 1
for n in names:
    offsets.append(pos); pos += len(n) + 1
ehsize, phsize = 64, 56
dyn_off = ehsize + 2 * phsize
dyn = b"".join(struct.pack("<qQ", 1, o) for o in offsets)
str_off = dyn_off + len(dyn) + 32
dyn += struct.pack("<qQ", 5, str_off) + struct.pack("<qQ", 0, 0)
total = str_off + len(strtab)
eh = b"\x7fELF" + bytes([2, 1, 1]) + bytes(9)
eh += struct.pack("<HHIQQQIHHHHHH", 3, 183, 1, 0, ehsize, 0, 0, ehsize, phsize, 2, 64, 0, 0)
ph = struct.pack("<IIQQQQQQ", 1, 5, 0, 0, 0, total, total, 0x1000)
ph += struct.pack("<IIQQQQQQ", 2, 6, dyn_off, dyn_off, dyn_off, len(dyn), len(dyn), 8)
open(out, "wb").write(eh + ph + dyn + strtab)
PYEOF
}

make_kept_tree() {
  local bin
  set -f
  for bin in $NTFSMAC_PRUNE_KEEP; do
    make_elf "$bin" libc.musl-aarch64.so.1
  done
  set +f
  make_elf /lib/ld-musl-aarch64.so.1
  ln -s ld-musl-aarch64.so.1 "$ROOT/lib/libc.musl-aarch64.so.1"
}

@test "a fully pruned tree has no leftovers and no missing kept binaries" {
  make_kept_tree
  [ -z "$(trim_leftovers "$ROOT")" ]
  [ -z "$(trim_missing_kept "$ROOT")" ]
}

@test "leftover prune targets are listed as guest-relative paths" {
  make_kept_tree
  mkdir -p "$ROOT/usr/lib/python3.12" "$ROOT/lib/modules/6.12.62/fs/zfs"
  run trim_leftovers "$ROOT"
  [[ "$output" == *"/usr/lib/python3.12"* ]] || false
  [[ "$output" == *"/lib/modules/6.12.62/fs/zfs"* ]] || false
  [[ "$output" != *"$ROOT"* ]] || false
}

@test "a missing kept binary is reported" {
  make_kept_tree
  rm "$ROOT/usr/sbin/rpc.mountd"
  run trim_missing_kept "$ROOT"
  [ "$output" = "/usr/sbin/rpc.mountd" ]
}

@test "the ELF resolver passes when every DT_NEEDED resolves, through symlinks and transitively" {
  make_kept_tree
  make_elf /usr/sbin/rpc.mountd libtirpc.so.3 libc.musl-aarch64.so.1
  make_elf /usr/lib/libtirpc.so.3.0.0 libgssapi_krb5.so.2
  ln -s libtirpc.so.3.0.0 "$ROOT/usr/lib/libtirpc.so.3"
  make_elf /usr/lib/libgssapi_krb5.so.2
  run trim_unresolved_libs "$ROOT"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "the ELF resolver reports a library removed from deep in the chain" {
  make_kept_tree
  make_elf /usr/sbin/rpc.mountd libtirpc.so.3
  make_elf /usr/lib/libtirpc.so.3 libgssapi_krb5.so.2
  run trim_unresolved_libs "$ROOT"
  [ "$status" -eq 0 ]
  [ "$output" = "/usr/lib/libtirpc.so.3 needs libgssapi_krb5.so.2" ]
}

@test "trim_main fails a rootfs the prune never ran on and never prints the host path" {
  make_kept_tree
  mkdir -p "$ROOT/usr/lib/python3.12"
  run trim_main --rootfs "$ROOT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"FAIL  prune did not run or was rolled back"* ]] || false
  [[ "$output" != *"$ROOT"* ]] || false
}

@test "trim_main passes a pruned rootfs that recorded the pyc constraint" {
  make_kept_tree
  mkdir -p "$ROOT/etc/apk" "$ROOT/lib/apk/db"
  printf 'bash\n!python3-pyc\n' > "$ROOT/etc/apk/world"
  printf 'P:bash\n' > "$ROOT/lib/apk/db/installed"
  run trim_main --rootfs "$ROOT"
  [ "$status" -eq 0 ]
  [[ "$output" != *"FAIL"* ]] || false
  [[ "$output" == *"Manual drive gate"* ]] || false
}

@test "python3 is recognized as virtual only when its apk entry has no origin and no files" {
  mkdir -p "$ROOT/lib/apk/db"
  printf 'P:bash\nV:5.3\no:bash\nR:bash\n\nP:python3\nV:20261207.101010\n\n' > "$ROOT/lib/apk/db/installed"
  trim_python_is_virtual "$ROOT"
  printf 'P:python3\nV:3.12.16-r0\no:python3\nR:python3.12\n\n' > "$ROOT/lib/apk/db/installed"
  run trim_python_is_virtual "$ROOT"
  [ "$status" -ne 0 ]
  printf 'P:bash\nV:5.3\n\n' > "$ROOT/lib/apk/db/installed"
  run trim_python_is_virtual "$ROOT"
  [ "$status" -ne 0 ]
}

# make_default_cache <marker> — a pruned rootfs at the path this checkout's runtime contract names,
# under a fake home, with the given rootfs.ver marker.
make_default_cache() {
  local home="$ROOT/home" base
  export NTFSMAC_RUNTIME_HOME_OVERRIDE="$home"
  base="$(bash -c 'source "$1/build/lib/lock.sh"; source "$1/cli/lib/runtime-alpine.sh"; runtime_alpine_load && runtime_alpine_cache_path "$2"' _ "$REPO_ROOT" "$home")"
  mkdir -p "$base"
  ROOT="$base/rootfs" make_kept_tree
  mkdir -p "$base/rootfs/etc/apk" "$base/rootfs/lib/apk/db"
  printf 'bash\n!python3-pyc\n' > "$base/rootfs/etc/apk/world"
  printf 'P:bash\n' > "$base/rootfs/lib/apk/db/installed"
  printf '%s' "$1" > "$base/rootfs.ver"
}

@test "trim_main with no --rootfs passes a cache whose marker matches this build" {
  local expected
  expected="$(bash -c 'source "$1/build/lib/lock.sh"; source "$1/cli/lib/runtime-alpine.sh"; runtime_alpine_load && printf %s "$ALPINE_RUNTIME_VERSION"' _ "$REPO_ROOT")"
  [ -n "$expected" ]
  make_default_cache "$expected"
  run trim_main
  [ "$status" -eq 0 ]
  [[ "$output" == *"PASS  cache marker matches this build's guest profile"* ]] || false
  [[ "$output" != *"FAIL"* ]] || false
}

@test "trim_main with no --rootfs fails a cache built by another guest profile" {
  make_default_cache "ntfsmac-alpine-v2|guest=000000000000"
  run trim_main
  [ "$status" -eq 1 ]
  [[ "$output" == *"FAIL  cache marker does not match"* ]] || false
}
