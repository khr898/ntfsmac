#!/bin/bash
# build/lib/dependency-pins.sh — security pins from sources.lock that the upstream sources don't
# carry themselves (T13 follow-up). Needs lock.sh sourced first.
#
# 1. CARGO_SECURITY_PINS: applied to a build-cache copy of an anylinuxfs crate. The submodule's own
#    Cargo.lock is never edited: build-all.sh and init-rootfs.sh copy each crate into a cache dir
#    first, and this runs on that copy.
# 2. GO_TOOLCHAIN: the exact Go release every Go build uses (gvproxy, init-rootfs), instead of
#    whatever `go` is on PATH or the go.mod minimum that GOTOOLCHAIN=auto would pick.
#
# Each cargo pin is `crate@exact-version`. A pin only applies to lockfiles that contain the crate. After
# updating, the lockfile is re-read and must hold exactly the pinned version and no older copy, so a
# resolver surprise fails the build instead of silently shipping the old, advised version.
#
# Sourced by build scripts: no `set -e` here (see lock.sh for why).

# apply_cargo_security_pins <crate_dir> <pin>...
apply_cargo_security_pins() {
  local crate_dir="$1"
  shift
  local lockfile="$crate_dir/Cargo.lock"
  if [[ ! -f "$lockfile" ]]; then
    echo "dependency-pins: HARD-STOP — no Cargo.lock in $crate_dir" >&2
    return 1
  fi
  local pin name version
  for pin in "$@"; do
    name="${pin%@*}"
    version="${pin#*@}"
    if [[ -z "$name" || -z "$version" || "$name" == "$pin" ]]; then
      echo "dependency-pins: HARD-STOP — malformed pin '$pin' (want crate@version)" >&2
      return 1
    fi
    grep -qx "name = \"$name\"" "$lockfile" || continue
    if ! (cd "$crate_dir" && cargo update -p "$name" --precise "$version" 2>&1); then
      echo "dependency-pins: HARD-STOP — cannot pin $name to $version in $crate_dir" >&2
      return 1
    fi
    if ! cargo_lock_versions "$lockfile" "$name" | grep -qx "$version"; then
      echo "dependency-pins: HARD-STOP — $name $version not in $lockfile after update" >&2
      return 1
    fi
    local other
    other="$(cargo_lock_versions "$lockfile" "$name" | grep -vx "$version" || true)"
    if [[ -n "$other" ]]; then
      echo "dependency-pins: HARD-STOP — $lockfile still also has $name $other next to pinned $version" >&2
      return 1
    fi
    echo "dependency-pins: $(basename "$crate_dir"): $name = $version"
  done
}

# cargo_lock_versions <Cargo.lock> <crate> — every version of <crate> in the lockfile, one per line.
cargo_lock_versions() {
  awk -v want="name = \"$2\"" '
    $0 == want { hit = 1; next }
    hit && /^version = / { gsub(/^version = "|"$/, ""); print; hit = 0 }
    /^\[\[package\]\]/ { hit = 0 }
  ' "$1"
}

# cargo_security_pins — the CARGO_SECURITY_PINS list from sources.lock, one pin per line.
cargo_security_pins() {
  local pins
  pins="$(lock_get CARGO_SECURITY_PINS)" || return 1
  tr ' ' '\n' <<<"$pins" | sed '/^$/d'
}

# use_locked_go_toolchain — export GOTOOLCHAIN=<GO_TOOLCHAIN> and confirm `go` really runs it.
# `go` fetches that exact release on first use, verified against the Go checksum database.
use_locked_go_toolchain() {
  local want got
  want="$(lock_get GO_TOOLCHAIN)" || return 1
  if [[ ! "$want" =~ ^go1\.[0-9]+\.[0-9]+$ ]]; then
    echo "dependency-pins: HARD-STOP — GO_TOOLCHAIN must be an exact release like go1.27.4 (got '$want')" >&2
    return 1
  fi
  export GOTOOLCHAIN="$want"
  got="$(go env GOVERSION 2>/dev/null)"
  if [[ "$got" != "$want" ]]; then
    echo "dependency-pins: HARD-STOP — go reports '${got:-nothing}', expected locked $want" >&2
    return 1
  fi
  echo "dependency-pins: Go toolchain $want"
}

# go_security_pins — the GO_SECURITY_PINS list from sources.lock, one module@version per line.
go_security_pins() {
  local pins
  pins="$(lock_get GO_SECURITY_PINS)" || return 1
  tr ' ' '\n' <<<"$pins" | sed '/^$/d'
}

# apply_go_security_pins <module_dir> <module@version>... — `go get` every pin in one resolve (so
# shared requirements settle together; go.sum entries come from the Go checksum database), then
# require each module to resolve to exactly its pin. Run after use_locked_go_toolchain.
apply_go_security_pins() {
  local module_dir="$1"
  shift
  if [[ ! -f "$module_dir/go.mod" ]]; then
    echo "dependency-pins: HARD-STOP — no go.mod in $module_dir" >&2
    return 1
  fi
  local pin
  for pin in "$@"; do
    if [[ "${pin%@*}" == "$pin" || -z "${pin%@*}" || -z "${pin#*@}" ]]; then
      echo "dependency-pins: HARD-STOP — malformed Go pin '$pin' (want module@version)" >&2
      return 1
    fi
  done
  if ! (cd "$module_dir" && go get "$@" 2>&1); then
    echo "dependency-pins: HARD-STOP — go get could not apply GO_SECURITY_PINS in $module_dir" >&2
    return 1
  fi
  local got
  for pin in "$@"; do
    got="$(cd "$module_dir" && go list -m -f '{{.Version}}' "${pin%@*}" 2>/dev/null)"
    if [[ "$got" != "${pin#*@}" ]]; then
      echo "dependency-pins: HARD-STOP — ${pin%@*} resolved to '${got:-nothing}', not pinned ${pin#*@}" >&2
      return 1
    fi
    echo "dependency-pins: $(basename "$module_dir"): ${pin%@*} = ${pin#*@}"
  done
}
