#!/usr/bin/env bats
# tests/cli/install.bats — 2-install-sh acceptance (PLAN.md §6, L4, L7, L10).
# Runs against a temp prefix using this repo's real, already-built vendor/bin artifacts.

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  SCRIPT="$REPO_ROOT/install.sh"
  PREFIX_DIR="$(mktemp -d)"
  export NTFSMAC_PREFIX="$PREFIX_DIR"
  # Scratch, never the real /usr/local/bin — a test run must never symlink into shared system
  # state. Nested one level so link_into_path()'s mkdir -p is actually exercised.
  SYMLINK_DIR="$(mktemp -d)/bin"
  export NTFSMAC_PATH_SYMLINK="$SYMLINK_DIR/ntfsmac"
  export NTFSMAC_SKIP_ROOT_CHECK=1
  export NTFSMAC_SKIP_RUNTIME_INIT=1
  export NTFSMAC_RUNTIME_HOME_OVERRIDE="$PREFIX_DIR/runtime-home"
  # install.sh wipes <target home>/.anylinuxfs/alpine-* caches; never let it resolve the real
  # user's home (via dscl) and delete their live guest cache.
  export NTFSMAC_TARGET_HOME="$PREFIX_DIR/target-home"
  mkdir -p "$NTFSMAC_TARGET_HOME"
  # D10 refuses to update while anything is mounted over NFS. Pin "nothing mounted" so the
  # suite never depends on what the real machine has mounted right now.
  NFS_STUB_DIR="$PREFIX_DIR/nfs-stub"
  mkdir -p "$NFS_STUB_DIR"
  cat > "$NFS_STUB_DIR/mount" <<'STUB'
#!/bin/bash
[[ "$*" == *"-t nfs"* ]] && exit 0
exec /sbin/mount "$@"
STUB
  chmod +x "$NFS_STUB_DIR/mount"
  export PATH="$NFS_STUB_DIR:$PATH"
  EXPECTED_RELEASE="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$REPO_ROOT/gui/Info.plist")"
  EXPECTED_BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$REPO_ROOT/gui/Info.plist")"
}

teardown() {
  rm -rf "$PREFIX_DIR" "$(dirname "$SYMLINK_DIR")"
}

@test "installs into the temp prefix with the expected bin/libexec layout" {
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  [ -x "$PREFIX_DIR/bin/anylinuxfs" ]
  [ -x "$PREFIX_DIR/bin/ntfsmac" ]
  [ ! -e "$PREFIX_DIR/libexec/gvproxy" ]
  [ -x "$PREFIX_DIR/libexec/vmnet-helper" ]
  [ -x "$PREFIX_DIR/libexec/vmproxy" ]
  [ -x "$PREFIX_DIR/libexec/init-rootfs" ]
  [ -f "$PREFIX_DIR/lib/modules.squashfs" ]
  [ -x "$PREFIX_DIR/libexec/ntfsmac/commands/mount.sh" ]
  [ -f "$PREFIX_DIR/libexec/ntfsmac/lib/version.sh" ]
  [ -f "$PREFIX_DIR/libexec/ntfsmac/pf/ntfsmac.anchor.tmpl" ]
  [ -f "$PREFIX_DIR/libexec/ntfsmac/lib/product-info.plist" ]
}

@test "installed CLI version comes from the copied canonical app Info.plist" {
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  run cmp "$REPO_ROOT/gui/Info.plist" "$PREFIX_DIR/libexec/ntfsmac/lib/product-info.plist"
  [ "$status" -eq 0 ]
  run "$PREFIX_DIR/bin/ntfsmac" diagnose --json
  [ "$status" -eq 0 ]
  [[ "$output" == *"\"ntfsmac_version\":\"$EXPECTED_RELEASE\""* ]] || false
  [[ "$output" == *"\"build_version\":\"$EXPECTED_BUILD\""* ]]
}

@test "symlinks ntfsmac onto an already-on-PATH directory automatically" {
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  [ -L "$NTFSMAC_PATH_SYMLINK" ]
  [ "$(readlink "$NTFSMAC_PATH_SYMLINK")" = "$PREFIX_DIR/bin/ntfsmac" ]
  [[ "$output" == *"linked $NTFSMAC_PATH_SYMLINK"* ]]
}

@test "self-elevates via sudo when not root to enforce root:wheel installation" {
  unset NTFSMAC_SKIP_ROOT_CHECK
  local stub_dir
  stub_dir="$(mktemp -d)"
  cat > "$stub_dir/sudo" <<STUB
#!/bin/bash
echo "\$@" >> "$stub_dir/sudo.calls"
exit 0
STUB
  chmod +x "$stub_dir/sudo"
  PATH="$stub_dir:$PATH" run "$SCRIPT"
  [ "$status" -eq 0 ]
  [ -f "$stub_dir/sudo.calls" ]
  rm -rf "$stub_dir"
}

@test "no com.apple.quarantine xattr survives on any installed binary" {
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  run ! xattr -p com.apple.quarantine "$PREFIX_DIR/bin/anylinuxfs" >/dev/null 2>&1
  run ! xattr -p com.apple.quarantine "$PREFIX_DIR/libexec/vmnet-helper" >/dev/null 2>&1
}

@test "runtime update atomically replaces the signed executable inode" {
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  local old_inode
  old_inode="$(stat -f %i "$PREFIX_DIR/bin/anylinuxfs")"

  run "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(stat -f %i "$PREFIX_DIR/bin/anylinuxfs")" != "$old_inode" ]
  run cmp "$REPO_ROOT/vendor/bin/anylinuxfs" "$PREFIX_DIR/bin/anylinuxfs"
  [ "$status" -eq 0 ]
  run codesign --verify --strict "$PREFIX_DIR/bin/anylinuxfs"
  [ "$status" -eq 0 ]
  run "$PREFIX_DIR/bin/anylinuxfs" --version
  [ "$status" -eq 0 ]
  [[ "$output" == anylinuxfs* ]]
}

@test "NTFSMAC_REPO defaults to khr898/ntfsmac (no YOURUSERNAME literal)" {
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"khr898/ntfsmac"* ]] || false
  run grep -c "YOURUSERNAME" "$SCRIPT"
  [ "$status" -ne 0 ]
}

@test "NTFSMAC_REPO override is respected" {
  NTFSMAC_REPO="someoneelse/fork" run "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"someoneelse/fork"* ]]
}

@test "refuses to install on a non-arm64 host" {
  local stub_dir
  stub_dir="$(mktemp -d)"
  cat > "$stub_dir/uname" <<'STUB'
#!/bin/bash
[[ "$1" == "-m" ]] && echo "x86_64" || echo "Darwin"
STUB
  chmod +x "$stub_dir/uname"
  PATH="$stub_dir:$PATH" run "$SCRIPT"
  rm -rf "$stub_dir"
  [ "$status" -ne 0 ]
  [[ "$output" == *"arm64"* ]] || false
  [ ! -e "$PREFIX_DIR/bin/anylinuxfs" ]
}

@test "ntfsmac dispatcher routes to mount/unmount/diagnose" {
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  run "$PREFIX_DIR/bin/ntfsmac" diagnose --json
  [[ "$output" == \{*\} ]] || false
  [[ "$output" == *'"diagnostic_schema":8'* ]] || false
  [[ "$output" == *"\"ntfsmac_version\":\"$EXPECTED_RELEASE\""* ]]
}

@test "ntfsmac help lists every real command, none left off" {
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  run "$PREFIX_DIR/bin/ntfsmac" help
  [ "$status" -eq 0 ]
  [[ "$output" == *"mount "* ]] || false
  [[ "$output" == *"unmount "* ]] || false
  [[ "$output" == *"diagnose"* ]] || false
  [[ "$output" == *"uninstall"* ]]
}

@test "ntfsmac mount help reflects NTFS and ext support" {
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  run "$PREFIX_DIR/bin/ntfsmac" help
  [ "$status" -eq 0 ]
  [[ "$output" == *"NTFS"* ]] || false
  [[ "$output" == *"ext"* ]]
}

@test "ntfsmac with no args and --help both show the same help" {
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  run "$PREFIX_DIR/bin/ntfsmac"
  [ "$status" -eq 0 ]
  [[ "$output" == *"commands:"* ]] || false
  run "$PREFIX_DIR/bin/ntfsmac" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"commands:"* ]]
}

@test "ntfsmac with an unknown command exits non-zero and still shows help" {
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  run "$PREFIX_DIR/bin/ntfsmac" bogus
  [ "$status" -ne 0 ]
  [[ "$output" == *"unknown command"* ]] || false
  [[ "$output" == *"commands:"* ]]
}

@test "update: superseded guests in this product's folder go, settings and legacy ~/.anylinuxfs stay (D8/D10)" {
  local fake_home="$PREFIX_DIR/fakeuser_home"
  local profile="$fake_home/Library/Application Support/ntfsmac-cli"
  mkdir -p "$fake_home/.anylinuxfs/alpine-old-123" "$profile/alpine-old-789" "$profile/alpine-x.preserved-1"
  touch "$profile/config.toml"
  NTFSMAC_TARGET_USER="testuser" NTFSMAC_TARGET_HOME="$fake_home" run "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -d "$profile/alpine-old-789" ]
  [ ! -d "$profile/alpine-x.preserved-1" ]
  [ -f "$profile/config.toml" ]
  # Legacy state may be shared with a standalone anylinuxfs; the first mount migrates it safely.
  [ -d "$fake_home/.anylinuxfs/alpine-old-123" ]
}

@test "update: refuses to install anything while an NFS mount is active (D10)" {
  cat > "$NFS_STUB_DIR/mount" <<'STUB'
#!/bin/bash
[[ "$*" == *"-t nfs"* ]] && echo "192.168.64.2:/export on /Volumes/MyShare (nfs)"
exit 0
STUB
  run "$SCRIPT"
  [ "$status" -ne 0 ]
  [[ "$output" == *"unmount"* ]] || false
  [ ! -e "$PREFIX_DIR/bin/anylinuxfs" ]
}

@test "update: files a previous version left in libexec/ntfsmac are removed (D10)" {
  mkdir -p "$PREFIX_DIR/libexec/ntfsmac/commands" "$PREFIX_DIR/libexec/ntfsmac/guest"
  touch "$PREFIX_DIR/libexec/ntfsmac/commands/retired.sh" "$PREFIX_DIR/libexec/ntfsmac/guest/old.tar.zst" \
    "$PREFIX_DIR/libexec/ntfsmac/cli-tree.sha256"
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -e "$PREFIX_DIR/libexec/ntfsmac/commands/retired.sh" ]
  [ ! -e "$PREFIX_DIR/libexec/ntfsmac/guest/old.tar.zst" ]
  [ ! -e "$PREFIX_DIR/libexec/ntfsmac/cli-tree.sha256" ]
  [ -x "$PREFIX_DIR/libexec/ntfsmac/commands/mount.sh" ]
}

@test "setup_alpine_environment contract executes anylinuxfs init and announces readiness" {
  # Only a checkout without a built guest boots anylinuxfs at install; once build-guest.sh has run
  # here, the real tree bundles one, so use a guest-less copy.
  [ -x "$REPO_ROOT/vendor/bin/anylinuxfs" ] || skip "vendor/bin not built"
  make_tree_with_guest
  rm "$TREE/vendor/guest/guest.tar.xz"
  mkdir "$TREE/.git"
  local fake_home="$PREFIX_DIR/fakeuser_home"
  mkdir -p "$fake_home"
  local stub_bin
  stub_bin="$(mktemp -d)/anylinuxfs"
  cat > "$stub_bin" <<'STUB'
#!/bin/bash
if [[ "$1" == "init" ]]; then
  echo "STUB_INIT: SUDO_USER=$SUDO_USER HOME=$HOME"
  exit 0
fi
echo "anylinuxfs 0.18.0"
exit 0
STUB
  chmod +x "$stub_bin"

  export NTFSMAC_SKIP_RUNTIME_INIT=0
  export NTFSMAC_ANYLINUXFS_BIN="$stub_bin"
  NTFSMAC_TARGET_USER="testuser" NTFSMAC_TARGET_HOME="$fake_home" run "$TREE/install.sh"
  rm -rf "$(dirname "$stub_bin")"
  [ "$status" -eq 0 ]
  [[ "$output" == *"setting up microVM environment and installing Alpine runtime"* ]] || false
  [[ "$output" == *"environment setup complete — Alpine Linux runtime is ready."* ]]
}

@test "the suite's default setup never wipes caches in the real user's home" {
  # Regression: without NTFSMAC_TARGET_HOME, install.sh resolved the console user's real home via
  # dscl and wiped its live ~/.anylinuxfs/alpine-* guest cache whenever no NFS mount was active.
  local real_home="$PREFIX_DIR/decoy-real-home" stub_dir
  mkdir -p "$real_home/.anylinuxfs/alpine-9.9.9-000000000000-000000000000"
  stub_dir="$(mktemp -d)"
  cat > "$stub_dir/dscl" <<STUB
#!/bin/bash
echo "NFSHomeDirectory: $real_home"
STUB
  cat > "$stub_dir/mount" <<'STUB'
#!/bin/bash
[[ "$*" == *"-t nfs"* ]] && exit 0
exec /sbin/mount "$@"
STUB
  chmod +x "$stub_dir/dscl" "$stub_dir/mount"
  PATH="$stub_dir:$PATH" run "$SCRIPT"
  rm -rf "$stub_dir"
  [ "$status" -eq 0 ]
  [ -d "$real_home/.anylinuxfs/alpine-9.9.9-000000000000-000000000000" ]
}

# --- T16c: the bundled guest ------------------------------------------------------------------

# A throwaway copy of the source tree with a fixture guest, so the real vendor/ is never touched.
make_tree_with_guest() {
  TREE="$PREFIX_DIR/tree"
  mkdir -p "$TREE/vendor/guest" "$TREE/build/lib"
  cp "$REPO_ROOT/install.sh" "$TREE/"
  cp -R "$REPO_ROOT/cli" "$REPO_ROOT/gui" "$TREE/" 2>/dev/null || true
  cp -R "$REPO_ROOT/vendor/bin" "$REPO_ROOT/vendor/kernel" "$TREE/vendor/"
  cp "$REPO_ROOT/build/sources.lock" "$TREE/build/"
  cp "$REPO_ROOT/build/lib/lock.sh" "$TREE/build/lib/"
  printf 'guest' > "$TREE/vendor/guest/guest.tar.xz"
  printf 'GUEST_ARCHIVE=guest.tar.xz\nGUEST_ARCHIVE_SHA256=%s\nGUEST_RUNTIME_VERSION=x\n' \
    "$(shasum -a 256 "$TREE/vendor/guest/guest.tar.xz" | cut -d' ' -f1)" > "$TREE/build/guest.lock"
  printf 'source' > "$TREE/vendor/guest/ntfsmac-guest-source.tar"
}

@test "guest: a tree that ships the guest installs it next to lib/ and skips the network first boot" {
  [ -x "$REPO_ROOT/vendor/bin/anylinuxfs" ] || skip "vendor/bin not built"
  make_tree_with_guest
  unset NTFSMAC_SKIP_RUNTIME_INIT
  run "$TREE/install.sh"
  [ "$status" -eq 0 ]
  [ -f "$NTFSMAC_PREFIX/libexec/ntfsmac/guest/guest.tar.xz" ]
  [ -f "$NTFSMAC_PREFIX/libexec/ntfsmac/guest/guest.lock" ]
  [ ! -e "$NTFSMAC_PREFIX/libexec/ntfsmac/guest/ntfsmac-guest-source.tar" ]
  [[ "$output" != *"installing Alpine runtime"* ]] || false
  [[ "$output" == *"bundled guest"* ]] || false
}

@test "guest: an archive without its lock (or the reverse) is a HARD-STOP" {
  [ -x "$REPO_ROOT/vendor/bin/anylinuxfs" ] || skip "vendor/bin not built"
  make_tree_with_guest
  rm "$TREE/build/guest.lock"
  run "$TREE/install.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"HARD-STOP"* ]] || false
}

@test "guest: a git checkout with the committed lock but no built archive installs without a guest" {
  [ -x "$REPO_ROOT/vendor/bin/anylinuxfs" ] || skip "vendor/bin not built"
  make_tree_with_guest
  rm "$TREE/vendor/guest/guest.tar.xz"
  mkdir "$TREE/.git"
  run "$TREE/install.sh"
  [ "$status" -eq 0 ]
  [ ! -e "$NTFSMAC_PREFIX/libexec/ntfsmac/guest/guest.tar.xz" ]
  [[ "$output" == *"build/build-guest.sh"* ]] || false
  # Only this developer install may set the guest up online; it says so explicitly.
  [ -f "$NTFSMAC_PREFIX/libexec/ntfsmac/guest/online-setup-allowed" ]
}

@test "guest: a release install never carries the online-setup marker" {
  [ -x "$REPO_ROOT/vendor/bin/anylinuxfs" ] || skip "vendor/bin not built"
  make_tree_with_guest
  run "$TREE/install.sh"
  [ "$status" -eq 0 ]
  [ ! -e "$NTFSMAC_PREFIX/libexec/ntfsmac/guest/online-setup-allowed" ]
}

@test "guest: a release tree with the lock but no archive is still a HARD-STOP" {
  [ -x "$REPO_ROOT/vendor/bin/anylinuxfs" ] || skip "vendor/bin not built"
  make_tree_with_guest
  rm "$TREE/vendor/guest/guest.tar.xz"
  run "$TREE/install.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"HARD-STOP"* ]] || false
}

@test "guest: an archive that doesn't match its lock is a HARD-STOP" {
  [ -x "$REPO_ROOT/vendor/bin/anylinuxfs" ] || skip "vendor/bin not built"
  make_tree_with_guest
  printf 'tampered' > "$TREE/vendor/guest/guest.tar.xz"
  run "$TREE/install.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"sha256"* ]] || false
}

# D8: the GUI's helper stages its own runtime tree, separate from any CLI install.
@test "product: --product app --prefix stages a GUI runtime with no PATH link" {
  local runtime="$PREFIX_DIR/gui runtime"
  unset NTFSMAC_PREFIX
  run "$SCRIPT" --product app --prefix "$runtime"
  [ "$status" -eq 0 ]
  [ -x "$runtime/bin/anylinuxfs" ]
  [ "$(cat "$runtime/libexec/ntfsmac/product")" = "app" ]
  [ ! -e "$NTFSMAC_PATH_SYMLINK" ]
  grep -qF "LIBEXEC=\"$runtime/libexec/ntfsmac\"" "$runtime/bin/ntfsmac"
}

@test "product: a CLI install carries no product marker" {
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -e "$PREFIX_DIR/libexec/ntfsmac/product" ]
}

@test "product: unknown products and a missing --prefix value are a HARD-STOP" {
  run "$SCRIPT" --product other
  [ "$status" -ne 0 ]
  [[ "$output" == *"HARD-STOP"* ]] || false
  run "$SCRIPT" --prefix
  [ "$status" -ne 0 ]
  [[ "$output" == *"HARD-STOP"* ]] || false
}

@test "product: the dispatcher help no longer claims to remove the GUI helper" {
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  ! grep -q 'GUI helper' "$PREFIX_DIR/bin/ntfsmac"
}
