#!/usr/bin/env bats
# tests/cli/install-hardening.bats — T11 (next_ver security audit F2, F3, F7).
# Exercises install.sh functions directly (sourced in a subshell), so no vendor/bin build is needed.

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  SCRIPT="$REPO_ROOT/install.sh"
  FIXTURE_DIR="$(mktemp -d)"
  FAKE_HOME="$FIXTURE_DIR/home"
  mkdir -p "$FAKE_HOME/Library/Application Support/ntfsmac-cli"
  STUB_DIR="$FIXTURE_DIR/stubs"
  mkdir -p "$STUB_DIR"
  CHOWN_LOG="$FIXTURE_DIR/chown.log"
  # Record any chown instead of running it.
  cat > "$STUB_DIR/chown" <<STUB
#!/bin/bash
echo "chown \$*" >> "$CHOWN_LOG"
STUB
  chmod +x "$STUB_DIR/chown"
}

teardown() {
  rm -rf "$FIXTURE_DIR"
}

# Runs one install.sh function in a fresh bash with the stubs first on PATH.
run_install_fn() {
  run bash -c 'source "$1"; shift; "$@"' _ "$SCRIPT" "$@"
}

# --- F2: root must never recursively chown the user's profile folder ---------------------------

@test "F2: setup_alpine_environment never chowns the user's profile folder" {
  local stub_bin="$STUB_DIR/anylinuxfs"
  printf '#!/bin/bash\nexit 0\n' > "$stub_bin"
  chmod +x "$stub_bin"
  PATH="$STUB_DIR:$PATH" NTFSMAC_SKIP_RUNTIME_INIT=0 NTFSMAC_ANYLINUXFS_BIN="$stub_bin" \
    run_install_fn setup_alpine_environment "$(id -un)" "$FAKE_HOME" ""
  [ "$status" -eq 0 ]
  [ ! -s "$CHOWN_LOG" ]
}

@test "F2: install.sh source has no recursive chown into the target home" {
  run grep -nE 'chown[[:space:]]+-R[^#]*target_home' "$SCRIPT"
  [ "$status" -ne 0 ]
}

# --- F3: retired with the proxy setting (the guest ships with ntfsmac; nothing downloads) -------

@test "F3: install.sh no longer takes or writes a network proxy" {
  ! grep -nE 'valid_proxy_url|save_proxy_to_config|_write_proxy_config|--proxy' "$SCRIPT" || false
}

# --- F7: insecure prefix ancestry ---------------------------------------------------------------

@test "F7: insecure_prefix_component accepts a tree owned by the required uid" {
  mkdir -p "$FIXTURE_DIR/a/b"
  chmod 755 "$FIXTURE_DIR/a" "$FIXTURE_DIR/a/b"
  run_install_fn insecure_prefix_component "$FIXTURE_DIR/a/b/ntfsmac" "$(id -u)" "$FIXTURE_DIR"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "F7: insecure_prefix_component names a group/world-writable ancestor" {
  mkdir -p "$FIXTURE_DIR/a/b"
  chmod 777 "$FIXTURE_DIR/a"
  run_install_fn insecure_prefix_component "$FIXTURE_DIR/a/b/ntfsmac" "$(id -u)" "$FIXTURE_DIR"
  [ "$status" -ne 0 ]
  [ "$output" = "$FIXTURE_DIR/a" ]
}

@test "F7: insecure_prefix_component names a symlinked component" {
  mkdir -p "$FIXTURE_DIR/real"
  ln -s "$FIXTURE_DIR/real" "$FIXTURE_DIR/link"
  run_install_fn insecure_prefix_component "$FIXTURE_DIR/link/ntfsmac" "$(id -u)" "$FIXTURE_DIR"
  [ "$status" -ne 0 ]
  [ "$output" = "$FIXTURE_DIR/link" ]
}

@test "F7: insecure_prefix_component names an ancestor owned by someone else" {
  mkdir -p "$FIXTURE_DIR/a"
  run_install_fn insecure_prefix_component "$FIXTURE_DIR/a/ntfsmac" 0 "$FIXTURE_DIR"
  [ "$status" -ne 0 ]
  [ "$output" = "$FIXTURE_DIR/a" ]
}

@test "F7: real /usr/local/ntfsmac default prefix is checked when root, not when overridden" {
  run grep -n 'refuse_insecure_prefix' "$SCRIPT"
  [ "$status" -eq 0 ]
  # Explicit NTFSMAC_PREFIX (dev/tests) skips the check even when assuming root.
  NTFSMAC_INSTALL_ASSUME_ROOT=1 NTFSMAC_PREFIX="$FIXTURE_DIR/p" run_install_fn refuse_insecure_prefix
  [ "$status" -eq 0 ]
}
