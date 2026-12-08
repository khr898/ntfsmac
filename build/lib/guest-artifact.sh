#!/bin/bash
# guest_artifact_check <archive> <lock> — release packaging gate for the bundled guest (T16c).
# Every release package (CLI tarball, app bundle) must ship vendor/guest/guest.tar.zst with the
# build/guest.lock that build/build-guest.sh wrote for it: sha256 must match and the guest must be
# built for this checkout's runtime version (runtime_alpine_load must have run). Returns 1 with a
# HARD-STOP message otherwise, so no release ever falls back to a first-run network download.
guest_artifact_check() {
  local archive="$1" lock="$2" want sum version
  if [[ ! -f "$archive" || ! -f "$lock" ]]; then
    echo "guest: HARD-STOP — no bundled guest (run build/build-guest.sh; it needs this Mac's hypervisor and network)" >&2
    return 1
  fi
  want="$(awk -F= '$1 == "GUEST_ARCHIVE_SHA256" { print $2; exit }' "$lock")"
  version="$(awk -F= '$1 == "GUEST_RUNTIME_VERSION" { sub(/^[^=]*=/, ""); print; exit }' "$lock")"
  sum="$(shasum -a 256 "$archive" | cut -d' ' -f1)"
  if [[ ! "$want" =~ ^[0-9a-f]{64}$ || "$sum" != "$want" ]]; then
    echo "guest: HARD-STOP — vendor/guest/guest.tar.zst does not match build/guest.lock" >&2
    return 1
  fi
  if [[ -z "${ALPINE_RUNTIME_VERSION:-}" || "$version" != "$ALPINE_RUNTIME_VERSION" ]]; then
    echo "guest: HARD-STOP — the bundled guest was built for another runtime version; re-run build/build-guest.sh" >&2
    return 1
  fi
}

# Run directly (build/lib/guest-artifact.sh [archive] [lock]) to gate a release from this checkout.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  set -euo pipefail
  _guest_repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
  # shellcheck source=build/lib/lock.sh
  source "$_guest_repo/build/lib/lock.sh"
  # shellcheck source=cli/lib/runtime-alpine.sh
  source "$_guest_repo/cli/lib/runtime-alpine.sh"
  runtime_alpine_load
  guest_artifact_check "${1:-$_guest_repo/vendor/guest/guest.tar.zst}" "${2:-$_guest_repo/build/guest.lock}"
fi
