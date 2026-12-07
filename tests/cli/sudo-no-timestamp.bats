#!/usr/bin/env bats
# tests/cli/sudo-no-timestamp.bats — T12c: the CLI's self-elevation must never reuse or leave
# behind a cached sudo timestamp (`sudo -k <command>`: always prompt, don't update the cache).

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  STUB_DIR="$(mktemp -d)"
  ARGV_LOG="$STUB_DIR/argv"
  cat > "$STUB_DIR/sudo" <<STUB
#!/bin/bash
printf '%s\n' "\$@" > "$ARGV_LOG"
exit 0
STUB
  chmod +x "$STUB_DIR/sudo"
}

teardown() {
  rm -rf "$STUB_DIR"
}

reexec_argv() {
  [ "$EUID" -ne 0 ] || skip "self-elevation only runs for non-root users"
  run env -u NTFSMAC_SKIP_ROOT_CHECK PATH="$STUB_DIR:$PATH" bash "$REPO_ROOT/cli/commands/$1" "${@:2}"
  [ "$status" -eq 0 ]
  [ -f "$ARGV_LOG" ]
  ARGV=()
  while IFS= read -r line; do ARGV+=("$line"); done < "$ARGV_LOG"
}

@test "mount re-execs with sudo -k" {
  reexec_argv mount.sh disk4s1
  [ "${ARGV[0]}" = "-k" ]
  [ "${ARGV[1]}" = "$REPO_ROOT/cli/commands/mount.sh" ]
  [ "${ARGV[2]}" = "disk4s1" ]
}

@test "unmount re-execs with sudo -k" {
  reexec_argv unmount.sh disk4s1
  [ "${ARGV[0]}" = "-k" ]
  [ "${ARGV[1]}" = "$REPO_ROOT/cli/commands/unmount.sh" ]
}

@test "uninstall re-execs with sudo -k" {
  reexec_argv uninstall.sh
  [ "${ARGV[0]}" = "-k" ]
  [ "${ARGV[1]}" = "$REPO_ROOT/cli/commands/uninstall.sh" ]
}

@test "no CLI command re-execs through a plain cached-timestamp sudo" {
  run grep -nE 'exec sudo "\$0"' "$REPO_ROOT"/cli/commands/*.sh
  [ "$status" -ne 0 ]
}

@test "install.sh re-execs with sudo -k" {
  [ "$EUID" -ne 0 ] || skip "self-elevation only runs for non-root users"
  run env -u NTFSMAC_SKIP_ROOT_CHECK PATH="$STUB_DIR:$PATH" bash "$REPO_ROOT/install.sh"
  [ "$status" -eq 0 ]
  ARGV=()
  while IFS= read -r line; do ARGV+=("$line"); done < "$ARGV_LOG"
  [ "${ARGV[0]}" = "-k" ]
  [ "${ARGV[${#ARGV[@]}-1]}" = "$REPO_ROOT/install.sh" ]
}
