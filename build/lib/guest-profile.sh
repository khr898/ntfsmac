#!/bin/bash
# Guest setup profile: a content hash of every repo file that decides what the first-boot guest
# setup installs or removes. cli/lib/runtime-alpine.sh embeds the hash (NTFSMAC_GUEST_PROFILE) in
# both the cache directory name and the rootfs.ver marker, so changing the guest setup always
# initializes a fresh cache side-by-side instead of silently reusing a rootfs built by the old
# setup. Build-time only: the installed CLI carries the constant, not these files.

GUEST_PROFILE_FILES=(
  build/alpine-packages.trimmed.txt
  build/lib/patch-runtime-alpine.sh
  build/lib/guest-prune.sh
)

# Prints the 12-hex-digit profile hash for the checkout at $1.
guest_profile_compute() {
  local repo_root="$1" rel
  for rel in "${GUEST_PROFILE_FILES[@]}" build/sources.lock; do
    if [[ ! -f "$repo_root/$rel" ]]; then
      echo "guest-profile: HARD-STOP — missing $rel" >&2
      return 1
    fi
  done
  (
    cd "$repo_root" || exit 1
    for rel in "${GUEST_PROFILE_FILES[@]}"; do
      printf '%s\0' "$rel"
      cat "$rel"
      printf '\0'
    done
    # The pinned guest NFS start script is guest content too.
    grep -E '^ENTRYPOINT_' build/sources.lock
  ) | shasum -a 256 | cut -c1-12
}

# Fails the build when runtime-alpine.sh's constant no longer matches the guest setup files.
guest_profile_verify() {
  local repo_root="$1" actual
  actual="$(guest_profile_compute "$repo_root")" || return 1
  if [[ "$actual" != "${NTFSMAC_GUEST_PROFILE:-}" ]]; then
    echo "guest-profile: HARD-STOP — guest setup changed; set NTFSMAC_GUEST_PROFILE=\"$actual\" in cli/lib/runtime-alpine.sh" >&2
    return 1
  fi
}
