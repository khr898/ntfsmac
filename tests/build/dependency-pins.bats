#!/usr/bin/env bats
# tests/build/dependency-pins.bats — T13 follow-up: sources.lock security pins (Cargo crates applied
# to build-cache copies, exact Go toolchain). Offline: `cargo` and `go` are stubs on PATH.

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  WORK="$(mktemp -d)"
  mkdir -p "$WORK/bin" "$WORK/crate" "$WORK/gomod"
  printf 'module example\n\ngo 1.25\n' > "$WORK/gomod/go.mod"
  cat > "$WORK/crate/Cargo.lock" <<'LOCK'
version = 4

[[package]]
name = "libkrun"
version = "1.19.3"

[[package]]
name = "serde_json"
version = "1.0.149"
LOCK
  # Stub cargo: `cargo update -p NAME --precise VER` rewrites NAME's version in ./Cargo.lock,
  # unless STUB_CARGO_MODE says otherwise.
  cat > "$WORK/bin/cargo" <<'STUB'
#!/bin/bash
[[ "${STUB_CARGO_MODE:-}" == "fail" ]] && { echo "error: no matching package" >&2; exit 101; }
[[ "${STUB_CARGO_MODE:-}" == "noop" ]] && exit 0
name="$3"; ver="$5"
awk -v n="name = \"$name\"" -v v="$ver" '
  $0 == n { print; hit = 1; next }
  hit && /^version = / { print "version = \"" v "\""; hit = 0; next }
  { print }' Cargo.lock > Cargo.lock.new && mv Cargo.lock.new Cargo.lock
if [[ "${STUB_CARGO_MODE:-}" == "duplicate" ]]; then
  printf '\n[[package]]\nname = "%s"\nversion = "0.0.1"\n' "$name" >> Cargo.lock
fi
STUB
  # Stub go: `env GOVERSION`; `get` records module@version lines into ./resolved (unless told to
  # fail); `list -m -f ... MOD` prints MOD's version from ./resolved (or STUB_GO_LIST_OVERRIDE).
  cat > "$WORK/bin/go" <<'STUB'
#!/bin/bash
case "$1" in
  env) [[ "$2" == "GOVERSION" ]] && echo "${STUB_GO_VERSION:-$GOTOOLCHAIN}" ;;
  get) [[ "${STUB_GO_GET_FAIL:-}" == "1" ]] && { echo "go: conflicting requirements" >&2; exit 1; }
       shift; for p in "$@"; do echo "${p%@*} ${p#*@}"; done >> resolved ;;
  list) [[ -n "${STUB_GO_LIST_OVERRIDE:-}" ]] && { echo "$STUB_GO_LIST_OVERRIDE"; exit 0; }
        awk -v m="${!#}" '$1 == m { v = $2 } END { print v }' resolved 2>/dev/null ;;
esac
STUB
  chmod +x "$WORK/bin/cargo" "$WORK/bin/go"
}

teardown() {
  rm -rf "$WORK"
}

pins() {
  run bash -c 'PATH="$1:$PATH"; source "$2/build/lib/lock.sh"; source "$2/build/lib/dependency-pins.sh"; shift 2; apply_cargo_security_pins "$@"' \
    _ "$WORK/bin" "$REPO_ROOT" "$@"
}

versions() {
  bash -c 'source "$1/build/lib/dependency-pins.sh"; cargo_lock_versions "$2" "$3"' _ "$REPO_ROOT" "$WORK/crate/Cargo.lock" "$1"
}

@test "pins present crates to the exact version" {
  pins "$WORK/crate" libkrun@1.19.8 serde_json@1.0.157
  [ "$status" -eq 0 ]
  [ "$(versions libkrun)" = "1.19.8" ]
  [ "$(versions serde_json)" = "1.0.157" ]
}

@test "skips pins for crates the lockfile doesn't have" {
  pins "$WORK/crate" url@2.5.9
  [ "$status" -eq 0 ]
  [ "$(versions libkrun)" = "1.19.3" ]
}

@test "fails when cargo can't apply a pin" {
  STUB_CARGO_MODE=fail pins "$WORK/crate" libkrun@1.19.8
  [ "$status" -ne 0 ]
  [[ "$output" == *"HARD-STOP"*"libkrun"* ]]
}

@test "fails when the lockfile doesn't end up at the pinned version" {
  STUB_CARGO_MODE=noop pins "$WORK/crate" libkrun@1.19.8
  [ "$status" -ne 0 ]
  [[ "$output" == *"not in"* ]]
}

@test "fails when an older copy of the crate is still in the lockfile" {
  STUB_CARGO_MODE=duplicate pins "$WORK/crate" libkrun@1.19.8
  [ "$status" -ne 0 ]
  [[ "$output" == *"still also has libkrun 0.0.1"* ]]
}

@test "rejects malformed pins" {
  pins "$WORK/crate" libkrun
  [ "$status" -ne 0 ]
  [[ "$output" == *"malformed"* ]]
}

@test "fails without a Cargo.lock" {
  pins "$WORK/bin" libkrun@1.19.8
  [ "$status" -ne 0 ]
}

@test "real sources.lock pins libkrun to at least 1.19.7 (D1 balloon fix)" {
  run "$REPO_ROOT/build/lib/lock.sh" get CARGO_SECURITY_PINS
  [ "$status" -eq 0 ]
  [[ " $output " =~ \ libkrun@1\.19\.([0-9]+)\  ]]
  [ "${BASH_REMATCH[1]}" -ge 7 ]
}

go_toolchain() {
  run bash -c 'PATH="$1:$PATH"; source "$2/build/lib/lock.sh"; source "$2/build/lib/dependency-pins.sh"; use_locked_go_toolchain && echo "GOTOOLCHAIN=$GOTOOLCHAIN"' \
    _ "$WORK/bin" "$REPO_ROOT"
}

@test "exports the locked Go toolchain" {
  go_toolchain
  [ "$status" -eq 0 ]
  want="$("$REPO_ROOT/build/lib/lock.sh" get GO_TOOLCHAIN)"
  [[ "$output" == *"GOTOOLCHAIN=$want"* ]]
}

@test "fails when go runs a different toolchain" {
  STUB_GO_VERSION=go1.25.0 go_toolchain
  [ "$status" -ne 0 ]
  [[ "$output" == *"HARD-STOP"* ]]
}

@test "refuses a non-exact GO_TOOLCHAIN" {
  printf 'GO_TOOLCHAIN=auto\n' > "$WORK/lock"
  NTFSMAC_SOURCES_LOCK="$WORK/lock" go_toolchain
  [ "$status" -ne 0 ]
  [[ "$output" == *"exact release"* ]]
}

@test "every Go build uses the locked toolchain" {
  grep -q 'use_locked_go_toolchain' "$REPO_ROOT/build/build-gvproxy.sh"
  grep -q 'use_locked_go_toolchain' "$REPO_ROOT/build/init-rootfs.sh"
}

gopins() {
  run bash -c 'PATH="$1:$PATH"; source "$2/build/lib/lock.sh"; source "$2/build/lib/dependency-pins.sh"; shift 2; apply_go_security_pins "$@"' \
    _ "$WORK/bin" "$REPO_ROOT" "$@"
}

@test "Go pins resolve each module to its exact version" {
  gopins "$WORK/gomod" golang.org/x/net@v0.62.0 google.golang.org/grpc@v1.83.2
  [ "$status" -eq 0 ]
  [[ "$output" == *"golang.org/x/net = v0.62.0"* ]]
  [[ "$output" == *"google.golang.org/grpc = v1.83.2"* ]]
}

@test "Go pins fail when a module resolves to another version" {
  STUB_GO_LIST_OVERRIDE=v0.63.0 gopins "$WORK/gomod" golang.org/x/net@v0.62.0
  [ "$status" -ne 0 ]
  [[ "$output" == *"resolved to 'v0.63.0', not pinned v0.62.0"* ]]
}

@test "Go pins fail when go get fails" {
  STUB_GO_GET_FAIL=1 gopins "$WORK/gomod" golang.org/x/net@v0.62.0
  [ "$status" -ne 0 ]
  [[ "$output" == *"HARD-STOP"* ]]
}

@test "Go pins reject malformed entries and a missing go.mod" {
  gopins "$WORK/gomod" golang.org/x/net
  [ "$status" -ne 0 ]
  gopins "$WORK/crate" golang.org/x/net@v0.62.0
  [ "$status" -ne 0 ]
}

@test "init-rootfs applies Go and Cargo security pins before building" {
  grep -q 'apply_go_security_pins' "$REPO_ROOT/build/init-rootfs.sh"
  grep -q 'apply_cargo_security_pins' "$REPO_ROOT/build/init-rootfs.sh"
  grep -q 'apply_cargo_security_pins' "$REPO_ROOT/build/build-all.sh"
}

@test "every GitHub Actions step is pinned to a full commit SHA" {
  run grep -hnE '^\s*-?\s*uses:' "$REPO_ROOT"/.github/workflows/*.yml
  [ "$status" -eq 0 ]
  bad="$(printf '%s\n' "$output" | grep -vE 'uses: [A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+@[0-9a-f]{40}( |$)' || true)"
  [ -z "$bad" ] || { echo "not SHA-pinned: $bad"; false; }
}

@test "CI builds with the locked Go toolchain" {
  want="$("$REPO_ROOT/build/lib/lock.sh" get GO_TOOLCHAIN)"
  run grep -hoE "go-version: '[^']+'" "$REPO_ROOT"/.github/workflows/*.yml
  [ "$status" -eq 0 ]
  while IFS= read -r line; do
    [ "$line" = "go-version: '${want#go}'" ] || { echo "mismatch: $line vs $want"; false; }
  done <<<"$output"
}
