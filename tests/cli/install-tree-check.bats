#!/usr/bin/env bats
# tests/cli/install-tree-check.bats — T11 item B (audit F6): sudo'd commands refuse to run from an
# install tree another local user could have planted files in.

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  LIB="$REPO_ROOT/cli/lib/install-tree-check.sh"
  FIXTURE_DIR="$(cd -P "$(mktemp -d)" && pwd)"
  PREFIX="$FIXTURE_DIR/prefix"
  mkdir -p "$PREFIX/bin" "$PREFIX/libexec/ntfsmac/commands" "$PREFIX/libexec/ntfsmac/lib" "$PREFIX/libexec/ntfsmac/pf"
  printf '#!/bin/bash\n' > "$PREFIX/libexec/ntfsmac/commands/mount.sh"
  printf '#!/bin/bash\n' > "$PREFIX/libexec/ntfsmac/lib/nfs-mount.sh"
  printf '#!/bin/bash\n' > "$PREFIX/bin/anylinuxfs"
  printf 'x\n' > "$PREFIX/libexec/vmproxy"
  chmod -R go-w "$FIXTURE_DIR"
  COMMANDS="$PREFIX/libexec/ntfsmac/commands"
  ME="$(id -u)"
}

teardown() {
  chmod -R u+w "$FIXTURE_DIR" 2>/dev/null
  rm -rf "$FIXTURE_DIR"
}

check() {
  run bash -c 'source "$1"; ntfsmac_insecure_tree_component "$2" "$3" "$4"' _ "$LIB" "$@"
}

@test "a clean tree owned by the allowed uid passes" {
  check "$COMMANDS" "$ME" "$FIXTURE_DIR"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "a world-writable lib dir is refused" {
  chmod o+w "$PREFIX/libexec/ntfsmac/lib"
  check "$COMMANDS" "$ME" "$FIXTURE_DIR"
  [ "$status" -ne 0 ]
  [ "$output" = "$PREFIX/libexec/ntfsmac/lib" ]
}

@test "a world-writable sourced file is refused" {
  chmod o+w "$PREFIX/libexec/ntfsmac/lib/nfs-mount.sh"
  check "$COMMANDS" "$ME" "$FIXTURE_DIR"
  [ "$status" -ne 0 ]
  [ "$output" = "$PREFIX/libexec/ntfsmac/lib/nfs-mount.sh" ]
}

@test "a world-writable vendored binary is refused" {
  chmod o+w "$PREFIX/bin/anylinuxfs"
  check "$COMMANDS" "$ME" "$FIXTURE_DIR"
  [ "$status" -ne 0 ]
  [ "$output" = "$PREFIX/bin/anylinuxfs" ]
}

@test "a world-writable ancestor of the tree is refused" {
  chmod o+w "$PREFIX"
  check "$COMMANDS" "$ME" "$FIXTURE_DIR"
  [ "$status" -ne 0 ]
  [ "$output" = "$PREFIX" ]
}

@test "a tree owned by a uid other than root or the invoking user is refused" {
  check "$COMMANDS" 4242 "$FIXTURE_DIR"
  [ "$status" -ne 0 ]
}

@test "group-writable is allowed only for wheel/admin groups" {
  chmod g+w "$PREFIX/libexec/ntfsmac/lib/nfs-mount.sh"
  local gid
  gid="$(stat -f '%g' "$PREFIX/libexec/ntfsmac/lib/nfs-mount.sh")"
  check "$COMMANDS" "$ME" "$FIXTURE_DIR"
  if [[ "$gid" == "0" || "$gid" == "80" ]]; then
    [ "$status" -eq 0 ]
  else
    [ "$status" -ne 0 ]
  fi
}

@test "assert wrapper prints a refusal and fails for an unsafe tree" {
  chmod o+w "$PREFIX/libexec/ntfsmac/lib"
  run bash -c 'source "$1"; SUDO_UID="$3" ntfsmac_assert_tree_not_world_writable "$2"' \
    _ "$LIB" "$COMMANDS" "$ME"
  [ "$status" -ne 0 ]
  [[ "$output" == *"refusing to run as root"* ]]
}

@test "the real repo cli tree passes for its owner" {
  run bash -c 'source "$1"; ntfsmac_insecure_tree_component "$2" "$3"' _ "$LIB" "$REPO_ROOT/cli/commands" "$ME"
  [ "$status" -eq 0 ] || { echo "offending: $output"; false; }
}

@test "mount, unmount and uninstall run the check as root before sourcing other libs" {
  local f first_check first_other
  for f in mount unmount uninstall; do
    first_check="$(grep -n 'ntfsmac_assert_tree_not_world_writable' "$REPO_ROOT/cli/commands/$f.sh" | head -1 | cut -d: -f1)"
    [ -n "$first_check" ] || { echo "$f.sh: no tree check"; false; }
    first_other="$(grep -nE '^source .*/lib/' "$REPO_ROOT/cli/commands/$f.sh" | grep -v install-tree-check | head -1 | cut -d: -f1)"
    if [ -n "$first_other" ]; then
      [ "$first_check" -lt "$first_other" ] || { echo "$f.sh: check after other sources"; false; }
    fi
  done
}
