#!/usr/bin/env bats
# T16c: release packaging refuses to ship without a matching bundled guest.

setup() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  WORK="$(mktemp -d "${BATS_TMPDIR:-${TMPDIR:-/tmp}}/guest-artifact.XXXXXX")"
  source "$REPO_ROOT/build/lib/lock.sh"
  source "$REPO_ROOT/cli/lib/runtime-alpine.sh"
  source "$REPO_ROOT/build/lib/guest-artifact.sh"
  runtime_alpine_load
  printf 'guest' > "$WORK/guest.tar.xz"
  printf 'GUEST_ARCHIVE_SHA256=%s\nGUEST_RUNTIME_VERSION=%s\n' \
    "$(shasum -a 256 "$WORK/guest.tar.xz" | cut -d' ' -f1)" "$ALPINE_RUNTIME_VERSION" > "$WORK/guest.lock"
}

teardown() { rm -rf "$WORK"; }

@test "guest artifact: a matching archive and lock pass" {
  run guest_artifact_check "$WORK/guest.tar.xz" "$WORK/guest.lock"
  [ "$status" -eq 0 ]
}

@test "guest artifact: run directly, it gates this checkout and fails closed without a guest" {
  run "$REPO_ROOT/build/lib/guest-artifact.sh" "$WORK/none" "$WORK/guest.lock"
  [ "$status" -ne 0 ] && [[ "$output" == *HARD-STOP* ]]
  run "$REPO_ROOT/build/lib/guest-artifact.sh" "$WORK/guest.tar.xz" "$WORK/guest.lock"
  [ "$status" -eq 0 ]
}

@test "guest artifact: missing, tampered or other-version guests are a HARD-STOP" {
  run guest_artifact_check "$WORK/none" "$WORK/guest.lock"
  [ "$status" -ne 0 ] && [[ "$output" == *HARD-STOP* ]]
  printf 'x' >> "$WORK/guest.tar.xz"
  run guest_artifact_check "$WORK/guest.tar.xz" "$WORK/guest.lock"
  [ "$status" -ne 0 ]
  printf 'GUEST_ARCHIVE_SHA256=%s\nGUEST_RUNTIME_VERSION=other\n' "$(shasum -a 256 "$WORK/guest.tar.xz" | cut -d' ' -f1)" > "$WORK/guest.lock"
  run guest_artifact_check "$WORK/guest.tar.xz" "$WORK/guest.lock"
  [ "$status" -ne 0 ]
}

@test "guest artifact: every release packager ships the guest and runs the gate" {
  grep -qF 'build/lib/guest-artifact.sh' "$REPO_ROOT/build/package-app.sh"
  grep -qF '"$cli_stage/vendor/guest/guest.tar.xz"' "$REPO_ROOT/build/package-app.sh"
  grep -qF '"$cli_stage/build/guest.lock"' "$REPO_ROOT/build/package-app.sh"
  grep -qF 'build/lib/guest-artifact.sh' "$REPO_ROOT/build.command"
  grep -qF 'build/guest.lock' "$REPO_ROOT/build.command"
}

@test "guest artifact: the GPL source bundle never goes into the CLI tarball or the app" {
  grep -qF -- "--exclude 'vendor/guest/ntfsmac-guest-source*'" "$REPO_ROOT/build.command"
  ! grep -q 'ntfsmac-guest-source' "$REPO_ROOT/build/package-app.sh"
}

@test "guest artifact: releases are built on a Mac, so no workflow packages one without the guest" {
  [ ! -e "$REPO_ROOT/.github/workflows/package-dmg.yml" ]
  ! grep -rqE 'package-app\.sh|make-dmg\.sh' "$REPO_ROOT/.github/workflows" || false
}

@test "guest artifact: Finder .DS_Store files never go into the CLI tarball" {
  grep -qF -- "--exclude '.DS_Store'" "$REPO_ROOT/build.command"
}

@test "guest artifact: agent tool folders (.claude) never go into the CLI tarball" {
  grep -qF -- "--exclude '.claude'" "$REPO_ROOT/build.command"
}

@test "guest artifact: CLI tarball entries are owned by root, never by the builder's account" {
  grep -qF -- "--uid 0 --gid 0 --uname root --gname root" "$REPO_ROOT/build.command"
}
