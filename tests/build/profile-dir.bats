#!/usr/bin/env bats
# T16c/D8: anylinuxfs and init-rootfs read their state folder from NTFSMAC_PROFILE_DIR and their log
# folder from NTFSMAC_LOG_DIR, so the CLI and the GUI each keep a separate guest + settings under
# ~/Library/Application Support and nothing lands in ~/.anylinuxfs. Unset = upstream behaviour.
# A set but unsafe value (relative, empty, `..`) is an error, never a silent fallback.

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  SRC="${NTFSMAC_TEST_ANYLINUXFS_SRC:-$REPO_ROOT/vendor/src/anylinuxfs}"
  [ -f "$SRC/anylinuxfs/src/main.rs" ] || skip "anylinuxfs submodule not checked out"
  WORK="$(mktemp -d "${BATS_TMPDIR:-${TMPDIR:-/tmp}}/profile-dir.XXXXXX")"
  mkdir -p "$WORK/anylinuxfs" "$WORK/init-rootfs"
  cp -R "$SRC/anylinuxfs/src" "$WORK/anylinuxfs/src"
  cp "$SRC/init-rootfs/main.go" "$WORK/init-rootfs/main.go"
}

teardown() {
  if [ -n "${WORK:-}" ]; then rm -rf "$WORK"; fi
}

patch_anylinuxfs() {
  run bash -c 'source "$1/build/lib/patch-profile-dir.sh"; patch_anylinuxfs_profile_dir "$2"' _ "$REPO_ROOT" "$WORK"
}

patch_init_rootfs() {
  run bash -c 'source "$1/build/lib/patch-profile-dir.sh"; patch_init_rootfs_profile_dir "$2/init-rootfs"' _ "$REPO_ROOT" "$WORK"
}

@test "profile dir: anylinuxfs profile and config path come from the override, else ~/.anylinuxfs" {
  patch_anylinuxfs
  [ "$status" -eq 0 ]
  local f="$WORK/anylinuxfs/src/main.rs"
  grep -qF 'let profile_path = ntfsmac_dir_override("NTFSMAC_PROFILE_DIR")?' "$f"
  grep -qF '.unwrap_or_else(|| home_dir.join(".anylinuxfs"));' "$f"
  grep -qF 'let config_file_path = profile_path.join("config.toml");' "$f"
  ! grep -qF 'let config_file_path = home_dir.join(".anylinuxfs").join("config.toml");' "$f"
}

@test "profile dir: all three macOS log folders honour NTFSMAC_LOG_DIR and the folder is created" {
  patch_anylinuxfs
  [ "$status" -eq 0 ]
  local f="$WORK/anylinuxfs/src/main.rs"
  [ "$(grep -c 'ntfsmac_dir_override("NTFSMAC_LOG_DIR")' "$f")" -eq 3 ]
  ! grep -qE '^    let log_dir = home_dir\.join\("Library"\)\.join\("Logs"\);' "$f"
  ! grep -qE 'let log_dir = config\.paths\.home_dir\.join\("Library"\)\.join\("Logs"\);' "$f"
  grep -A3 -F 'ntfsmac_dir_override("NTFSMAC_LOG_DIR")?' "$f" | grep -qF 'fs::create_dir_all(&dir)'
}

@test "profile dir: the validator rejects relative, empty and parent-dir values and is unit-tested" {
  patch_anylinuxfs
  [ "$status" -eq 0 ]
  local f="$WORK/anylinuxfs/src/main.rs"
  grep -qF 'pub(crate) fn ntfsmac_dir_override(name: &str) -> anyhow::Result<Option<PathBuf>>' "$f"
  grep -qF 'Component::ParentDir' "$f"
  grep -qF 'is_absolute()' "$f"
  grep -qF 'mod ntfsmac_dir_override_tests' "$f"
  [ "$(grep -c '// ntfsmac-profile-dir:begin' "$f")" -eq 1 ]
}

@test "profile dir: init-rootfs user store honours NTFSMAC_PROFILE_DIR with the same rules" {
  patch_init_rootfs
  [ "$status" -eq 0 ]
  local f="$WORK/init-rootfs/main.go"
  grep -qF 'userStore := ntfsmacUserStore(userHomeDir)' "$f"
  ! grep -qF 'userStore := filepath.Join(userHomeDir, ".anylinuxfs")' "$f"
  grep -qF 'func ntfsmacUserStore(userHomeDir string) string {' "$f"
  grep -qF 'os.LookupEnv("NTFSMAC_PROFILE_DIR")' "$f"
  grep -qF 'filepath.IsAbs(dir)' "$f"
}

@test "profile dir: patching twice is a HARD-STOP-free no-op (idempotent)" {
  patch_anylinuxfs
  [ "$status" -eq 0 ]
  cp "$WORK/anylinuxfs/src/main.rs" "$WORK/once.rs"
  patch_anylinuxfs
  [ "$status" -eq 0 ]
  cmp -s "$WORK/once.rs" "$WORK/anylinuxfs/src/main.rs"
  patch_init_rootfs
  cp "$WORK/init-rootfs/main.go" "$WORK/once.go"
  patch_init_rootfs
  [ "$status" -eq 0 ]
  cmp -s "$WORK/once.go" "$WORK/init-rootfs/main.go"
}

@test "profile dir: a drifted profile_path line is a HARD-STOP" {
  sed -i '' 's/let profile_path = home_dir.join(".anylinuxfs");/let profile_path = home_dir.join(".alfs");/' "$WORK/anylinuxfs/src/main.rs"
  patch_anylinuxfs
  [ "$status" -ne 0 ]
  [[ "$output" == *"HARD-STOP"* ]] || false
}

@test "profile dir: build-all.sh and init-rootfs.sh apply the patch to their cache copies" {
  grep -qF 'source "$SCRIPT_DIR/lib/patch-profile-dir.sh"' "$REPO_ROOT/build/build-all.sh"
  grep -qE '^  patch_anylinuxfs_profile_dir "\$CACHE_DIR" \|\| return 1' "$REPO_ROOT/build/build-all.sh"
  grep -qF 'source "$SCRIPT_DIR/lib/patch-profile-dir.sh"' "$REPO_ROOT/build/init-rootfs.sh"
  grep -qE 'patch_init_rootfs_profile_dir "\$CACHE_DIR/init-rootfs" \|\| return 1' "$REPO_ROOT/build/init-rootfs.sh"
}
