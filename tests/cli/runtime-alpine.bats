#!/usr/bin/env bats

setup() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  TEST_HOME="$(mktemp -d)"
  LOCK_FIXTURE="$(mktemp)"
  cp "$REPO_ROOT/build/sources.lock" "$LOCK_FIXTURE"
  export NTFSMAC_SOURCES_LOCK="$LOCK_FIXTURE"
  # shellcheck source=../../build/lib/lock.sh
  source "$REPO_ROOT/build/lib/lock.sh"
  # shellcheck source=../../cli/lib/runtime-alpine.sh
  source "$REPO_ROOT/cli/lib/runtime-alpine.sh"
  runtime_alpine_load
  unset NTFSMAC_PRODUCT NTFSMAC_PROFILE_DIR NTFSMAC_LOG_DIR
  export NTFSMAC_UPSTREAM_ANYLINUXFS_CELLARS="$TEST_HOME/no-such-cellar"
  PROFILE="$TEST_HOME/Library/Application Support/ntfsmac-cli"
  LEGACY="$TEST_HOME/.anylinuxfs"
  # Unless a test ships a guest (make_guest_archive), run as a developer install with no built
  # guest, the only kind allowed anylinuxfs's online first boot.
  mkdir -p "$TEST_HOME/dev-guest"
  : > "$TEST_HOME/dev-guest/online-setup-allowed"
  export NTFSMAC_GUEST_ARCHIVE_DIR="$TEST_HOME/dev-guest"
}

teardown() {
  rm -rf "$TEST_HOME"
  rm -f "$LOCK_FIXTURE"
}

make_initialized_cache() {
  local base
  base="$(runtime_alpine_cache_path "$TEST_HOME")"
  mkdir -p "$base/rootfs/bin" "$base/rootfs/usr/sbin" "$base/rootfs/usr/local/bin" "$base/rootfs/etc"
  printf '%s' "$ALPINE_RUNTIME_VERSION" > "$base/rootfs.ver"
  : > "$base/rootfs/bin/bash"
  : > "$base/rootfs/usr/sbin/rpc.nfsd"
  : > "$base/rootfs/usr/local/bin/entrypoint.sh"
  : > "$base/rootfs/vmproxy"
  printf 'rpc_pipefs\nnfsd\n' > "$base/rootfs/etc/fstab"
}

@test "derives one digest-only pull reference plus tag-aware cache and marker from sources.lock" {
  [[ "$ALPINE_RUNTIME_REF" == "docker.io/library/alpine@sha256:"* ]] || false
  [[ "$ALPINE_RUNTIME_BASE_DIR" == "alpine-${ALPINE_RUNTIME_TAG}-"* ]] || false
  [[ "$ALPINE_RUNTIME_VERSION" == *"digest=${ALPINE_RUNTIME_DIGEST}"* ]] || false
  [[ "$ALPINE_RUNTIME_VERSION" == *"anylinuxfs="* ]] || false
  [[ "$ALPINE_RUNTIME_REF" != *"latest"* ]] || false
  [[ "$ALPINE_RUNTIME_REF" != *":${ALPINE_RUNTIME_TAG}@"* ]]
}

@test "cache directory and marker carry the guest setup profile" {
  [[ "$NTFSMAC_GUEST_PROFILE" =~ ^[0-9a-f]{12}$ ]] || false
  [[ "$ALPINE_RUNTIME_BASE_DIR" == *"-g${NTFSMAC_GUEST_PROFILE:0:8}" ]] || false
  [[ "$ALPINE_RUNTIME_VERSION" == "ntfsmac-alpine-v2|"*"|guest=${NTFSMAC_GUEST_PROFILE}" ]] || false
}

@test "a cache built by an older guest setup is left untouched and a fresh one is initialized" {
  local digest_hex old_base
  digest_hex="${ALPINE_RUNTIME_DIGEST#sha256:}"
  old_base="$PROFILE/alpine-${ALPINE_RUNTIME_TAG}-${digest_hex:0:12}-$(lock_get ANYLINUXFS_COMMIT | cut -c1-12)"
  mkdir -p "$old_base/rootfs"
  printf 'ntfsmac-alpine-v1|tag=%s|digest=%s' "$ALPINE_RUNTIME_TAG" "$ALPINE_RUNTIME_DIGEST" > "$old_base/rootfs.ver"
  [ "$old_base" != "$(runtime_alpine_cache_path "$TEST_HOME")" ]
  run runtime_alpine_cache_state "$TEST_HOME"
  [ "$output" = "not_initialized" ]
  run runtime_alpine_prepare_cache "$TEST_HOME"
  [ "$status" -eq 0 ]
  [ -f "$old_base/rootfs.ver" ]
}

@test "clean initialization is reported without touching disk or starting a download" {
  run runtime_alpine_cache_state "$TEST_HOME"
  [ "$status" -eq 0 ]
  [ "$output" = "not_initialized" ]
  [ ! -e "$TEST_HOME/.anylinuxfs" ]
  [ ! -e "$PROFILE" ]
}

@test "a complete matching cache is reusable offline" {
  make_initialized_cache
  local failing_tools
  failing_tools="$(mktemp -d)"
  printf '#!/bin/bash\nexit 99\n' > "$failing_tools/curl"
  chmod +x "$failing_tools/curl"

  PATH="$failing_tools:$PATH" run runtime_alpine_prepare_cache "$TEST_HOME"
  rm -rf "$failing_tools"
  [ "$status" -eq 0 ]
  [[ "$output" == *"reusing pinned Alpine"* ]] || false
  [ "$(runtime_alpine_cache_state "$TEST_HOME")" = "initialized" ]
}

@test "legacy cache is kept until the new guest works" {
  mkdir -p "$TEST_HOME/.anylinuxfs/alpine/rootfs"
  run runtime_alpine_prepare_cache "$TEST_HOME"
  [ "$status" -eq 0 ]
  [[ "$output" == *"guest runtime is missing"* ]] || false
  [[ "$output" == *"one-time, ~1-2 min"* ]] || false
  [[ "$output" == *"removed once it works"* ]] || false
  [ -d "$TEST_HOME/.anylinuxfs/alpine/rootfs" ]
  [ ! -e "$(runtime_alpine_cache_path "$TEST_HOME")" ]
}

@test "digest or version mismatch is preserved before a fresh initialization" {
  local base
  base="$(runtime_alpine_cache_path "$TEST_HOME")"
  mkdir -p "$base/rootfs"
  printf 'wrong-digest-marker' > "$base/rootfs.ver"

  run runtime_alpine_prepare_cache "$TEST_HOME"
  [ "$status" -eq 0 ]
  [[ "$output" == *"preserved the incompatible"* ]] || false
  [ ! -e "$base" ]
  compgen -G "${base}.preserved-*" >/dev/null
}

@test "an interrupted initialization is preserved and safely retryable" {
  local base
  base="$(runtime_alpine_cache_path "$TEST_HOME")"
  mkdir -p "$base/oci/blobs"
  printf 'partial' > "$base/oci/blobs/download"

  run runtime_alpine_prepare_cache "$TEST_HOME"
  [ "$status" -eq 0 ]
  [[ "$output" == *"interrupted runs can be retried"* ]] || false
  [ ! -e "$base" ]
  compgen -G "${base}.preserved-*" >/dev/null
}

@test "upgrade and rollback caches remain independent" {
  make_initialized_cache
  local previous_base
  previous_base="$(runtime_alpine_cache_path "$TEST_HOME")"

  sed -i '' \
    's/^ALPINE_TAG=.*/ALPINE_TAG=3.23.6/; s/^ALPINE_DIGEST=.*/ALPINE_DIGEST=sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/' \
    "$LOCK_FIXTURE"
  runtime_alpine_load
  local upgraded_base
  upgraded_base="$(runtime_alpine_cache_path "$TEST_HOME")"

  [ "$previous_base" != "$upgraded_base" ]
  [ -d "$previous_base" ]
  run runtime_alpine_prepare_cache "$TEST_HOME"
  [ "$status" -eq 0 ]
  [[ "$output" == *"first run"* ]] || false
  [ -d "$previous_base" ]
  [ ! -e "$upgraded_base" ]
}

@test "invalid digest metadata fails closed" {
  sed -i '' 's/^ALPINE_DIGEST=.*/ALPINE_DIGEST=sha256:not-a-digest/' "$LOCK_FIXTURE"
  run runtime_alpine_load
  [ "$status" -ne 0 ]
  [[ "$output" == *"64 lowercase hexadecimal"* ]]
}

@test "runtime_alpine_resolve_home prioritizes NTFSMAC_RUNTIME_HOME_OVERRIDE" {
  export NTFSMAC_RUNTIME_HOME_OVERRIDE="/custom/override/home"
  run runtime_alpine_resolve_home
  [ "$status" -eq 0 ]
  [ "$output" = "/custom/override/home" ]
}

@test "runtime_alpine_resolve_home resolves SUDO_USER home directory when running as root" {
  local fake_home="$TEST_HOME/fakeuser"
  mkdir -p "$fake_home"
  local fake_bin="$TEST_HOME/bin"
  mkdir -p "$fake_bin"
  cat <<'EOF' > "$fake_bin/dscl"
#!/bin/bash
if [[ "$1" == "." && "$2" == "-read" && "$3" == "/Users/testuser" && "$4" == "NFSHomeDirectory" ]]; then
  echo "NFSHomeDirectory: $FAKE_USER_HOME"
  exit 0
fi
exit 1
EOF
  chmod +x "$fake_bin/dscl"

  unset NTFSMAC_RUNTIME_HOME_OVERRIDE
  PATH="$fake_bin:$PATH" NTFSMAC_TEST_EUID=0 SUDO_USER="testuser" FAKE_USER_HOME="$fake_home" run runtime_alpine_resolve_home
  [ "$status" -eq 0 ]
  [ "$output" = "$fake_home" ]
}

@test "runtime_alpine_resolve_home ignores invalid SUDO_USER characters" {
  unset NTFSMAC_RUNTIME_HOME_OVERRIDE
  HOME="$TEST_HOME" NTFSMAC_TEST_EUID=0 SUDO_USER="bad;user" run runtime_alpine_resolve_home
  [ "$status" -eq 0 ]
  [ "$output" = "$TEST_HOME" ]
}

@test "runtime_alpine_resolve_home falls back to HOME when not root" {
  unset NTFSMAC_RUNTIME_HOME_OVERRIDE
  HOME="$TEST_HOME" NTFSMAC_TEST_EUID=501 SUDO_USER="otheruser" run runtime_alpine_resolve_home
  [ "$status" -eq 0 ]
  [ "$output" = "$TEST_HOME" ]
}

make_superseded_caches() {
  local parent="$PROFILE"
  mkdir -p "$parent/alpine-3.23.4-aaaaaaaaaaaa-bbbbbbbbbbbb/rootfs" \
           "$parent/alpine-3.23.5-aaaaaaaaaaaa-bbbbbbbbbbbb-gcccccccc/rootfs" \
           "$parent/${ALPINE_RUNTIME_BASE_DIR}.preserved-20261201T101010Z/rootfs" \
           "$parent/alpine/rootfs" "$parent/alpine-notes" "$TEST_HOME/elsewhere"
  ln -s "$TEST_HOME/elsewhere" "$parent/alpine-3.23.3-aaaaaaaaaaaa-bbbbbbbbbbbb"
}

@test "a verified cache removes only superseded ntfsmac caches, never upstream's or a symlink" {
  make_initialized_cache
  make_superseded_caches
  runtime_alpine_vm_running() { return 1; }
  run runtime_alpine_prepare_cache "$TEST_HOME"
  [ "$status" -eq 0 ]
  [[ "$output" == *"removed 3 superseded Alpine runtime cache(s)"* ]] || false
  local parent="$PROFILE"
  [ ! -e "$parent/alpine-3.23.4-aaaaaaaaaaaa-bbbbbbbbbbbb" ]
  [ ! -e "$parent/alpine-3.23.5-aaaaaaaaaaaa-bbbbbbbbbbbb-gcccccccc" ]
  [ ! -e "$parent/${ALPINE_RUNTIME_BASE_DIR}.preserved-20261201T101010Z" ]
  [ -d "$(runtime_alpine_cache_path "$TEST_HOME")/rootfs" ]
  [ -d "$parent/alpine/rootfs" ] && [ -d "$parent/alpine-notes" ]
  [ -L "$parent/alpine-3.23.3-aaaaaaaaaaaa-bbbbbbbbbbbb" ] && [ -d "$TEST_HOME/elsewhere" ]
  [[ "$output" != *"$TEST_HOME"* ]] || false
}

@test "no cache is removed while any VM runs" {
  make_initialized_cache
  make_superseded_caches
  runtime_alpine_vm_running() { return 0; }
  run runtime_alpine_prepare_cache "$TEST_HOME"
  [ "$status" -eq 0 ]
  [[ "$output" != *"removed"* ]] || false
  [ -d "$PROFILE/alpine-3.23.4-aaaaaaaaaaaa-bbbbbbbbbbbb" ]
}

@test "nothing is removed until the new cache is verified complete" {
  make_superseded_caches
  runtime_alpine_vm_running() { return 1; }
  run runtime_alpine_prepare_cache "$TEST_HOME"
  [ "$status" -eq 0 ]
  [ -d "$PROFILE/alpine-3.23.4-aaaaaaaaaaaa-bbbbbbbbbbbb" ]
  [ -d "$PROFILE/alpine-3.23.5-aaaaaaaaaaaa-bbbbbbbbbbbb-gcccccccc" ]
}

@test "state lives in a per-product folder: CLI by default, app when the install tree says so" {
  [ "$(runtime_alpine_product)" = "ntfsmac-cli" ]
  [ "$(runtime_alpine_profile_dir "$TEST_HOME")" = "$PROFILE" ]
  [ "$(runtime_alpine_log_dir "$TEST_HOME")" = "$TEST_HOME/Library/Logs/ntfsmac-cli" ]
  [[ "$(runtime_alpine_cache_path "$TEST_HOME")" == "$PROFILE/alpine-"* ]] || false
  NTFSMAC_PRODUCT=app run runtime_alpine_profile_dir "$TEST_HOME"
  [ "$output" = "$TEST_HOME/Library/Application Support/ntfsmac-app" ]
  NTFSMAC_PRODUCT=../../etc run runtime_alpine_product
  [ "$output" = "ntfsmac-cli" ]
}

@test "the install tree's product file selects the GUI's folders" {
  local tree="$TEST_HOME/tree"
  mkdir -p "$tree/lib"
  cp "$REPO_ROOT/cli/lib/runtime-alpine.sh" "$tree/lib/"
  printf 'app\n' > "$tree/product"
  run bash -c 'source "$1/lib/runtime-alpine.sh"; runtime_alpine_product' _ "$tree"
  [ "$output" = "ntfsmac-app" ]
}

@test "use_dirs creates private profile and log folders and exports them for anylinuxfs" {
  runtime_alpine_use_dirs "$TEST_HOME"
  [ -d "$PROFILE" ] && [ -d "$TEST_HOME/Library/Logs/ntfsmac-cli" ]
  [ "$(stat -f %Lp "$PROFILE")" = "700" ]
  [ "$NTFSMAC_PROFILE_DIR" = "$PROFILE" ]
  [ "$NTFSMAC_LOG_DIR" = "$TEST_HOME/Library/Logs/ntfsmac-cli" ]
}

@test "use_dirs refuses a symlinked profile folder" {
  mkdir -p "$TEST_HOME/Library/Application Support" "$TEST_HOME/elsewhere"
  ln -s "$TEST_HOME/elsewhere" "$PROFILE"
  run runtime_alpine_use_dirs "$TEST_HOME"
  [ "$status" -ne 0 ]
  [[ "$output" == *"symlink"* ]] || false
}

@test "settings move over from ~/.anylinuxfs once, never over the new folder's own" {
  mkdir -p "$LEGACY"
  printf '[network]\nproxy = "http://p:1"\n' > "$LEGACY/config.toml"
  printf 'num_vcpus=2\n' > "$LEGACY/ntfsmac-vm-sizing"
  run runtime_alpine_prepare_cache "$TEST_HOME"
  [ "$status" -eq 0 ]
  cmp -s "$LEGACY/config.toml" "$PROFILE/config.toml"
  cmp -s "$LEGACY/ntfsmac-vm-sizing" "$PROFILE/ntfsmac-vm-sizing"
  printf 'changed\n' > "$LEGACY/config.toml"
  run runtime_alpine_prepare_cache "$TEST_HOME"
  [ "$(cat "$PROFILE/config.toml")" != "changed" ]
}

@test "a verified guest removes ~/.anylinuxfs when it only holds ntfsmac's files" {
  make_initialized_cache
  mkdir -p "$LEGACY/alpine/rootfs" "$LEGACY/alpine-3.23.4-aaaaaaaaaaaa-bbbbbbbbbbbb/rootfs" "$TEST_HOME/Library/Logs"
  touch "$LEGACY/config.toml" "$TEST_HOME/Library/Logs/anylinuxfs-x.log" "$TEST_HOME/Library/Logs/other.log"
  runtime_alpine_vm_running() { return 1; }
  run runtime_alpine_prepare_cache "$TEST_HOME"
  [ "$status" -eq 0 ]
  [ ! -e "$LEGACY" ]
  [ ! -e "$TEST_HOME/Library/Logs/anylinuxfs-x.log" ]
  [ -f "$TEST_HOME/Library/Logs/other.log" ]
  [ -f "$PROFILE/config.toml" ]
}

@test "unknown files in ~/.anylinuxfs and symlinks there are left alone" {
  make_initialized_cache
  mkdir -p "$LEGACY/alpine/rootfs" "$TEST_HOME/outside"
  touch "$LEGACY/mine.txt"
  ln -s "$TEST_HOME/outside" "$LEGACY/alpine-3.23.3-aaaaaaaaaaaa-bbbbbbbbbbbb"
  runtime_alpine_vm_running() { return 1; }
  run runtime_alpine_prepare_cache "$TEST_HOME"
  [ "$status" -eq 0 ]
  [[ "$output" == *"other files there were left alone"* ]] || false
  [ -f "$LEGACY/mine.txt" ] && [ -L "$LEGACY/alpine-3.23.3-aaaaaaaaaaaa-bbbbbbbbbbbb" ] && [ -d "$TEST_HOME/outside" ]
  [ ! -e "$LEGACY/alpine" ]
}

@test "the standalone anylinuxfs formula keeps its shared files in ~/.anylinuxfs" {
  make_initialized_cache
  mkdir -p "$LEGACY/alpine/rootfs" "$LEGACY/alpine-3.23.4-aaaaaaaaaaaa-bbbbbbbbbbbb" "$TEST_HOME/cellar"
  touch "$LEGACY/config.toml"
  export NTFSMAC_UPSTREAM_ANYLINUXFS_CELLARS="$TEST_HOME/cellar"
  runtime_alpine_vm_running() { return 1; }
  run runtime_alpine_prepare_cache "$TEST_HOME"
  [ "$status" -eq 0 ]
  [ -d "$LEGACY/alpine/rootfs" ] && [ -f "$LEGACY/config.toml" ]
  [ ! -e "$LEGACY/alpine-3.23.4-aaaaaaaaaaaa-bbbbbbbbbbbb" ]
}

@test "~/.anylinuxfs stays while a VM runs or before the new guest is verified" {
  mkdir -p "$LEGACY/alpine/rootfs"
  runtime_alpine_vm_running() { return 1; }
  run runtime_alpine_prepare_cache "$TEST_HOME"
  [ -d "$LEGACY/alpine/rootfs" ]
  make_initialized_cache
  runtime_alpine_vm_running() { return 0; }
  run runtime_alpine_prepare_cache "$TEST_HOME"
  [ -d "$LEGACY/alpine/rootfs" ]
}

@test "legacy_state reports none, ntfsmac_only or other_content" {
  [ "$(runtime_alpine_legacy_state "$TEST_HOME")" = "none" ]
  mkdir -p "$LEGACY/alpine"
  touch "$LEGACY/config.toml"
  [ "$(runtime_alpine_legacy_state "$TEST_HOME")" = "ntfsmac_only" ]
  touch "$LEGACY/notes"
  [ "$(runtime_alpine_legacy_state "$TEST_HOME")" = "other_content" ]
}

# --- T16c: the guest ships with ntfsmac and is unpacked offline on first use ---------------------

make_guest_archive() {
  local src="$TEST_HOME/guest-src" dir="$TEST_HOME/shipped"
  mkdir -p "$src/rootfs/bin" "$src/rootfs/usr/sbin" "$src/rootfs/usr/local/bin" "$src/rootfs/etc" "$dir"
  printf '%s' "${1:-$ALPINE_RUNTIME_VERSION}" > "$src/rootfs.ver"
  : > "$src/rootfs/bin/bash"; : > "$src/rootfs/usr/sbin/rpc.nfsd"
  : > "$src/rootfs/usr/local/bin/entrypoint.sh"; : > "$src/rootfs/vmproxy"
  printf 'rpc_pipefs\nnfsd\n' > "$src/rootfs/etc/fstab"
  xattr -w user.containers.override_stat "0:0:0100755" "$src/rootfs/bin/bash"
  /usr/bin/tar -c --xattrs --xz -f "$dir/guest.tar.xz" -C "$src" ./rootfs.ver ./rootfs
  printf 'GUEST_ARCHIVE=guest.tar.xz\nGUEST_ARCHIVE_SHA256=%s\nGUEST_RUNTIME_VERSION=%s\n' \
    "$(shasum -a 256 "$dir/guest.tar.xz" | cut -d' ' -f1)" "$ALPINE_RUNTIME_VERSION" > "$dir/guest.lock"
  export NTFSMAC_GUEST_ARCHIVE_DIR="$dir"
}

@test "first use unpacks the shipped guest offline: no download, complete cache, xattrs kept" {
  make_guest_archive
  local failing_tools
  failing_tools="$TEST_HOME/failing"
  mkdir -p "$failing_tools"
  for tool in curl init-rootfs; do printf '#!/bin/bash\nexit 99\n' > "$failing_tools/$tool"; chmod +x "$failing_tools/$tool"; done
  PATH="$failing_tools:$PATH" run runtime_alpine_prepare_cache "$TEST_HOME"
  [ "$status" -eq 0 ]
  [[ "$output" == *"bundled guest"* ]] || false
  [[ "$output" != *"download"* ]] || false
  [ "$(runtime_alpine_cache_state "$TEST_HOME")" = "initialized" ]
  [ "$(xattr -p user.containers.override_stat "$(runtime_alpine_cache_path "$TEST_HOME")/rootfs/bin/bash")" = "0:0:0100755" ]
  [ -z "$(find "$PROFILE" -maxdepth 1 -name '.unpack-*')" ]
}

# Regression: the guest shipped as .tar.zst, and macOS's tar runs an external `zstd` for that.
# The helper runs as root with only the system PATH (no Homebrew), so the unpack failed and no
# drive could be listed or mounted. The guest is .tar.xz, which macOS's tar reads by itself.
@test "the shipped guest unpacks with only the system's own tools on PATH" {
  make_guest_archive
  PATH="/usr/bin:/bin:/usr/sbin:/sbin" run runtime_alpine_prepare_cache "$TEST_HOME"
  [ "$status" -eq 0 ]
  [ "$(runtime_alpine_cache_state "$TEST_HOME")" = "initialized" ]
}

@test "a shipped guest whose sha256 doesn't match fails closed and leaves nothing behind" {
  make_guest_archive
  printf 'x' >> "$NTFSMAC_GUEST_ARCHIVE_DIR/guest.tar.xz"
  run runtime_alpine_prepare_cache "$TEST_HOME"
  [ "$status" -ne 0 ]
  [[ "$output" == *"does not match"* ]] || false
  [ ! -e "$(runtime_alpine_cache_path "$TEST_HOME")" ]
  [ -z "$(find "$PROFILE" -maxdepth 1 -name '.unpack-*')" ]
}

@test "a shipped guest built for another runtime version fails closed" {
  make_guest_archive
  sed -i '' 's/^GUEST_RUNTIME_VERSION=.*/GUEST_RUNTIME_VERSION=other/' "$NTFSMAC_GUEST_ARCHIVE_DIR/guest.lock"
  run runtime_alpine_prepare_cache "$TEST_HOME"
  [ "$status" -ne 0 ]
  [ ! -e "$(runtime_alpine_cache_path "$TEST_HOME")" ]
}

@test "an archive whose contents are not a complete guest fails closed" {
  make_guest_archive "ntfsmac-alpine-v2|wrong"
  run runtime_alpine_prepare_cache "$TEST_HOME"
  [ "$status" -ne 0 ]
  [ ! -e "$(runtime_alpine_cache_path "$TEST_HOME")" ]
  [ -z "$(find "$PROFILE" -maxdepth 1 -name '.unpack-*')" ]
}

@test "a guest lock without its archive fails closed instead of downloading" {
  make_guest_archive
  rm "$NTFSMAC_GUEST_ARCHIVE_DIR/guest.tar.xz"
  run runtime_alpine_prepare_cache "$TEST_HOME"
  [ "$status" -ne 0 ]
}

@test "an incompatible cache is set aside, replaced by the shipped guest, then cleaned up" {
  make_guest_archive
  local base
  base="$(runtime_alpine_cache_path "$TEST_HOME")"
  mkdir -p "$base/rootfs"
  printf 'wrong' > "$base/rootfs.ver"
  run runtime_alpine_prepare_cache "$TEST_HOME"
  [ "$status" -eq 0 ]
  [ "$(runtime_alpine_cache_state "$TEST_HOME")" = "initialized" ]
  [[ "$output" == *"preserved the incompatible"* ]] || false
  # once the new guest is verified, the preserved copy is superseded and removed (D10)
  ! compgen -G "${base}.preserved-*" >/dev/null
}

@test "a developer install with no built guest may still use the network first boot" {
  mkdir -p "$TEST_HOME/dev-guest"
  : > "$TEST_HOME/dev-guest/online-setup-allowed"
  export NTFSMAC_GUEST_ARCHIVE_DIR="$TEST_HOME/dev-guest"
  run runtime_alpine_prepare_cache "$TEST_HOME"
  [ "$status" -eq 0 ]
  [[ "$output" == *"first run"* ]] || false
}

# A release install always ships the guest. If it is missing, ntfsmac never sets a guest up
# online (anylinuxfs's own first boot would download one): it stops and says to reinstall.
@test "a release install whose bundled guest is missing refuses to go online" {
  export NTFSMAC_GUEST_ARCHIVE_DIR="$TEST_HOME/none"
  run runtime_alpine_prepare_cache "$TEST_HOME"
  [ "$status" -ne 0 ]
  [[ "$output" == *"reinstall ntfsmac"* ]] || false
  [[ "$output" != *"downloading"* ]] || false
  [ "$(runtime_alpine_cache_state "$TEST_HOME")" = "not_initialized" ]
}

@test "the archive location override is ignored as root" {
  make_guest_archive
  NTFSMAC_TEST_EUID=0 run runtime_alpine_guest_dir
  [ "$output" != "$NTFSMAC_GUEST_ARCHIVE_DIR" ]
}
