#!/usr/bin/env bats
# init-rootfs links vmrunner-sys's Rust staticlib through cgo. Go 1.27's cgo security check rejects
# a `#cgo LDFLAGS` input that carries LLVM bitcode, and every Rust staticlib does (the prebuilt std
# objects embed __LLVM,__bitcode). The archive is our own build of pinned source, so the build copy
# drops it from the vendored #cgo line and passes it through CGO_LDFLAGS, the builder's own input;
# the check stays on for every other cgo directive. A failed Go build must stop the build.

setup() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  SCRIPT="$REPO_ROOT/build/init-rootfs.sh"
  SRC="${NTFSMAC_TEST_ANYLINUXFS_SRC:-$REPO_ROOT/vendor/src/anylinuxfs}"
  WORK="$(mktemp -d "${BATS_TMPDIR:-${TMPDIR:-/tmp}}/init-rootfs-cgo.XXXXXX")"
}

teardown() {
  rm -rf "$WORK"
}

load_functions() {
  # shellcheck source=../../build/init-rootfs.sh
  source "$SCRIPT"
}

@test "init-rootfs cgo: the vendored #cgo archive line is removed exactly once, Hypervisor stays" {
  [ -f "$SRC/init-rootfs/vmrunner/vmrunner.go" ] || skip "pinned anylinuxfs source not available"
  mkdir -p "$WORK/init-rootfs/vmrunner"
  cp "$SRC/init-rootfs/vmrunner/vmrunner.go" "$WORK/init-rootfs/vmrunner/"
  load_functions
  run init_rootfs_unlink_cgo_archive "$WORK/init-rootfs"
  [ "$status" -eq 0 ]
  ! grep -q 'libvmrunner_sys.a' "$WORK/init-rootfs/vmrunner/vmrunner.go"
  grep -q '^#cgo darwin LDFLAGS: -framework Hypervisor$' "$WORK/init-rootfs/vmrunner/vmrunner.go"
  # nothing else changed
  [ "$(diff "$SRC/init-rootfs/vmrunner/vmrunner.go" "$WORK/init-rootfs/vmrunner/vmrunner.go" | grep -c '^[<>]')" -eq 1 ]
}

@test "init-rootfs cgo: a drifted #cgo line is a HARD-STOP, not a silent no-op" {
  mkdir -p "$WORK/init-rootfs/vmrunner"
  printf 'package vmrunner\n/*\n#cgo LDFLAGS: -lother\n*/\nimport "C"\n' > "$WORK/init-rootfs/vmrunner/vmrunner.go"
  load_functions
  run init_rootfs_unlink_cgo_archive "$WORK/init-rootfs"
  [ "$status" -ne 0 ]
  [[ "$output" == *"HARD-STOP"* ]] || false
}

@test "init-rootfs cgo: go build gets the absolute archive path through CGO_LDFLAGS" {
  mkdir -p "$WORK/bin" "$WORK/cache/init-rootfs" "$WORK/cache/vmrunner-sys/target"
  : > "$WORK/cache/vmrunner-sys/target/libvmrunner_sys.a"
  cat > "$WORK/bin/go" <<STUB
#!/bin/bash
printf '%s\n' "\$CGO_LDFLAGS" > "$WORK/cgo_ldflags"
STUB
  chmod +x "$WORK/bin/go"
  load_functions
  CACHE_DIR="$WORK/cache"
  PATH="$WORK/bin:$PATH" run build_init_rootfs_bin
  [ "$status" -eq 0 ]
  [ "$(cat "$WORK/cgo_ldflags")" = "$WORK/cache/vmrunner-sys/target/libvmrunner_sys.a" ]
}

@test "init-rootfs cgo: a missing archive or a failed go build returns non-zero" {
  mkdir -p "$WORK/bin" "$WORK/cache/init-rootfs"
  printf '#!/bin/bash\nexit 0\n' > "$WORK/bin/go"
  chmod +x "$WORK/bin/go"
  load_functions
  CACHE_DIR="$WORK/cache"
  PATH="$WORK/bin:$PATH" run build_init_rootfs_bin
  [ "$status" -ne 0 ]
  mkdir -p "$WORK/cache/vmrunner-sys/target"
  : > "$WORK/cache/vmrunner-sys/target/libvmrunner_sys.a"
  printf '#!/bin/bash\nexit 1\n' > "$WORK/bin/go"
  PATH="$WORK/bin:$PATH" run build_init_rootfs_bin
  [ "$status" -ne 0 ]
}

@test "init-rootfs cgo: vendoring a binary that was never built fails instead of signing nothing" {
  load_functions
  CACHE_DIR="$WORK/cache"
  BIN_DIR="$WORK/vendor-bin"
  run vendor_init_rootfs_bin
  [ "$status" -ne 0 ]
  [[ "$output" != *"vendored"* ]] || false
}

@test "init-rootfs cgo: main stops on a failed Go build or vendoring step" {
  grep -qE '^  build_init_rootfs_bin \|\| exit 1$' "$SCRIPT"
  grep -qE '^  vendor_init_rootfs_bin \|\| exit 1$' "$SCRIPT"
  grep -qE '^  init_rootfs_unlink_cgo_archive "\$CACHE_DIR/init-rootfs" \|\| (return|exit) 1$' "$SCRIPT"
}

@test "init-rootfs cgo: build-all treats an init-rootfs.sh failure as fatal on both runs" {
  local build_all="$REPO_ROOT/build/build-all.sh"
  ! grep -qE 'init-rootfs\.sh" \|\| true' "$build_all"
  ! grep -qE 'init-rootfs\.sh" \|\| echo "build-all: WARN' "$build_all"
  [ "$(grep -cE 'init-rootfs\.sh" \|\| \{ echo "build-all: HARD-STOP' "$build_all")" -eq 2 ]
}
