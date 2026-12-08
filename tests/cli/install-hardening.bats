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

# --- F3: proxy URL validation + safe config write ---------------------------------------------

@test "F3: valid_proxy_url accepts normal proxy URLs" {
  local url
  for url in "http://127.0.0.1:8888" "https://proxy.example.com" "socks5://10.0.0.1:1080" \
    "socks5h://p.example:1080/" "http://alice:s3cr%40t@proxy.example:3128"; do
    run_install_fn valid_proxy_url "$url"
    [ "$status" -eq 0 ] || { echo "rejected: $url"; false; }
  done
}

@test "F3: valid_proxy_url rejects injection-shaped values" {
  local url
  for url in 'http://x|y' 'http://a"b' $'http://a\nb' 'http://$(id)' 'http://a`id`' \
    'ftp://x' 'http://x;rm' 'http://x/path|w /tmp/pwn' '' 'http://'; do
    run_install_fn valid_proxy_url "$url"
    [ "$status" -ne 0 ] || { echo "accepted: $url"; false; }
  done
}

@test "F3: main refuses an invalid --proxy before installing anything" {
  NTFSMAC_SKIP_ROOT_CHECK=1 NTFSMAC_PREFIX="$FIXTURE_DIR/prefix" NTFSMAC_TARGET_HOME="$FAKE_HOME" \
    run bash "$SCRIPT" --no-path-link --proxy 'http://x|w /tmp/pwn'
  [ "$status" -ne 0 ]
  [[ "$output" == *"invalid proxy URL"* ]]
  [ ! -e "$FIXTURE_DIR/prefix" ]
  [ ! -e "$FAKE_HOME/Library/Application Support/ntfsmac-cli/config.toml" ]
}

@test "F3: save_proxy_to_config writes a new config" {
  run_install_fn save_proxy_to_config "$FAKE_HOME" "http://127.0.0.1:8888"
  [ "$status" -eq 0 ]
  run cat "$FAKE_HOME/Library/Application Support/ntfsmac-cli/config.toml"
  [[ "$output" == *'proxy = "http://127.0.0.1:8888"'* ]]
}

@test "F3: save_proxy_to_config replaces proxy and keeps other settings" {
  cat > "$FAKE_HOME/Library/Application Support/ntfsmac-cli/config.toml" <<'EOF'
[network]
helper = "vmnet"
proxy = "http://old:1"

[alpine]
proxy = "http://alpine-keep:2"
custom_packages = ["htop"]
EOF
  run_install_fn save_proxy_to_config "$FAKE_HOME" "http://new:9"
  [ "$status" -eq 0 ]
  run cat "$FAKE_HOME/Library/Application Support/ntfsmac-cli/config.toml"
  [[ "$output" == *'proxy = "http://new:9"'* ]]
  [[ "$output" != *"old:1"* ]]
  [[ "$output" == *'helper = "vmnet"'* ]]
  [[ "$output" == *'proxy = "http://alpine-keep:2"'* ]]
  [[ "$output" == *'custom_packages = ["htop"]'* ]]
}

@test "F3: save_proxy_to_config adds proxy under an existing [network] without one" {
  printf '[network]\nhelper = "vmnet"\n' > "$FAKE_HOME/Library/Application Support/ntfsmac-cli/config.toml"
  run_install_fn save_proxy_to_config "$FAKE_HOME" "http://p:1"
  [ "$status" -eq 0 ]
  run cat "$FAKE_HOME/Library/Application Support/ntfsmac-cli/config.toml"
  [ "$output" = $'[network]\nproxy = "http://p:1"\nhelper = "vmnet"' ]
}

@test "F3: save_proxy_to_config refuses a symlinked config.toml" {
  local victim="$FIXTURE_DIR/victim"
  echo "original" > "$victim"
  ln -s "$victim" "$FAKE_HOME/Library/Application Support/ntfsmac-cli/config.toml"
  run_install_fn save_proxy_to_config "$FAKE_HOME" "http://p:1"
  [ "$status" -ne 0 ]
  [[ "$output" == *"symlink"* ]]
  [ "$(cat "$victim")" = "original" ]
}

@test "F3: save_proxy_to_config refuses a symlinked profile directory" {
  local elsewhere="$FIXTURE_DIR/elsewhere"
  mkdir -p "$elsewhere"
  rm -rf "$FAKE_HOME/Library/Application Support/ntfsmac-cli"
  ln -s "$elsewhere" "$FAKE_HOME/Library/Application Support/ntfsmac-cli"
  run_install_fn save_proxy_to_config "$FAKE_HOME" "http://p:1"
  [ "$status" -ne 0 ]
  [ ! -e "$elsewhere/config.toml" ]
}

@test "F3: as root, the proxy config is written as the target user via sudo -u" {
  local sudo_log="$FIXTURE_DIR/sudo.log"
  cat > "$STUB_DIR/sudo" <<STUB
#!/bin/bash
echo "sudo \$1 \$2" >> "$sudo_log"
shift 2
exec "\$@"
STUB
  chmod +x "$STUB_DIR/sudo"
  PATH="$STUB_DIR:$PATH" NTFSMAC_INSTALL_ASSUME_ROOT=1 \
    run_install_fn save_proxy_to_config "$FAKE_HOME" "http://p:1" "someuser"
  [ "$status" -eq 0 ]
  run cat "$sudo_log"
  [ "$output" = "sudo -u someuser" ]
  run cat "$FAKE_HOME/Library/Application Support/ntfsmac-cli/config.toml"
  [[ "$output" == *'proxy = "http://p:1"'* ]]
  [ ! -s "$CHOWN_LOG" ]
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
