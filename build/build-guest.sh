#!/bin/bash
# build/build-guest.sh — builds the guest every ntfsmac release ships (T16c, D-S2 frozen per release).
#
# Runs the real first boot on this Mac, exactly the code path users ran before T16c (patched
# init-rootfs → vm-setup.sh → guest prune), into an empty scratch home, then:
#   1. checks the result with tests/live/verify-trim.sh (hard gate),
#   2. writes build/guest-manifest.txt (every installed Alpine package, name-version + origin),
#   3. archives the guest cache (rootfs + rootfs.ver, no OCI layers) to vendor/guest/guest.tar.xz
#      with bsdtar --xattrs: libkrun keeps guest ownership/mode in the user.containers.override_stat
#      xattr, so xattrs, symlinks and hardlinks must survive (tests/build/build-guest.bats); every
#      com.apple.* xattr and AppleDouble entry is dropped from the stream,
#      after emptying logs/caches/tmp, a HARD-STOP leak audit (this Mac's paths, names, password
#      URLs), one fixed mtime and root as the header owner, so the archive is reproducible,
#   4. writes build/guest.lock: the archive's sha256 and the runtime version it was built for.
# Commit guest-manifest.txt and guest.lock; the archive itself ships in the release packages.
#
# Needs the hypervisor entitlement and network (Docker Hub, the Alpine mirror, GitHub), so it is a
# local release step: GitHub CI has no nested virtualization. Requires `build/build-all.sh` first.
#
#   build/build-guest.sh                        # real first boot, then steps 1-4
#   build/build-guest.sh --from-cache <dir>     # steps 1-4 on an existing guest cache directory
# Options: --out <dir> (archive folder), --lock <file>, --manifest <file>, --skip-verify-trim (tests).
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &>/dev/null && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=lib/lock.sh
source "$SCRIPT_DIR/lib/lock.sh"
# shellcheck source=../cli/lib/runtime-alpine.sh
source "$REPO_ROOT/cli/lib/runtime-alpine.sh"

stop() { echo "build-guest: HARD-STOP — $*" >&2; exit 1; }

# guest_manifest <rootfs> — "name-version origin=<aports origin>" per installed package, sorted.
# Read from apk's own database, the same data `apk info -v` prints, without booting the guest.
# Virtual packages (`apk add --virtual`, like the python3 placeholder) hold no files and come
# from no Alpine recipe, so they are left out.
guest_manifest() {
  local db="$1/lib/apk/db/installed"
  [[ -f "$db" && ! -L "$db" ]] || stop "no apk database in the guest rootfs"
  awk -F: '
    function emit() {
      if (p != "" && !(t == "virtual meta package" && o == "")) print p "-" v " origin=" (o != "" ? o : p)
      p = v = o = t = ""
    }
    /^P:/ { p = substr($0, 3) }
    /^V:/ { v = substr($0, 3) }
    /^o:/ { o = substr($0, 3) }
    /^T:/ { t = substr($0, 3) }
    /^$/  { emit() }
    END   { emit() }
  ' "$db" | LC_ALL=C sort
}

# Filters a pax tar stream (stdin -> stdout), dropping every com.apple.* xattr (quarantine,
# provenance, Spotlight "where from"). Stripping on disk can't work: macOS re-adds
# com.apple.provenance to files a tracked process writes. Guest xattrs (override_stat) are kept.
drop_host_xattrs() {
  /usr/bin/python3 -I -c '
import sys, tarfile
src = tarfile.open(fileobj=sys.stdin.buffer, mode="r|")
dst = tarfile.open(fileobj=sys.stdout.buffer, mode="w|", format=tarfile.PAX_FORMAT)
for m in src:
    m.pax_headers = {k: v for k, v in m.pax_headers.items() if "com.apple." not in k}
    dst.addfile(m, src.extractfile(m) if m.isreg() else None)
dst.close()
'
}

# Empties what the first boot leaves behind that says when and where the guest was built: apk's log
# (with build times), package caches, tmp and shell history. Guest config is left as it is.
scrub_guest() {
  local dir
  for dir in var/log var/cache tmp; do
    if [[ -d "$1/$dir" && ! -L "$1/$dir" ]]; then
      find "$1/$dir" -mindepth 1 -delete
    fi
  done
  rm -f "$1"/root/.*_history
}

# audit_guest_leaks <rootfs> — HARD-STOP if any file (binaries included) holds this Mac's home path,
# any /Users/ or macOS temp-directory (/var/folders/) path, its user or host name, or a URL with a
# password in it (a proxy, say). Prints the files, never the matched text.
audit_guest_leaks() {
  local user host hits patterns=(-e "/Users/" -e "/var/folders/")
  user="$(id -un)"
  host="$(hostname -s 2>/dev/null || true)"
  [[ "$HOME" != / && -n "$HOME" ]] && patterns+=(-e "$HOME")
  [[ ${#user} -ge 3 && "$user" != root ]] && patterns+=(-e "$user")
  [[ ${#host} -ge 3 && "$host" != localhost ]] && patterns+=(-e "$host")
  hits="$( { grep -rlaF "${patterns[@]}" "$1" 2>/dev/null || true
             grep -rlaE '[A-Za-z][A-Za-z0-9+.-]*://[^/:@[:space:]]+:[^/@[:space:]]+@' "$1" 2>/dev/null || true
           } | LC_ALL=C sort -u)"
  if [[ -n "$hits" ]]; then
    printf '  %s\n' "${hits//"$1"/rootfs}" >&2
    stop "the guest holds this Mac's paths, names or a password URL (files above); not archiving it"
  fi
}

# Sets every entry to one fixed time (2000-01-01 UTC) so the archive says nothing about when it was
# built and the same guest always gives the same sha256.
fix_guest_times() {
  find "$@" -exec env TZ=UTC touch -h -t 200001010000 {} +
}

# first_boot <work> — installs the built tree into a scratch prefix and runs `anylinuxfs init` with a
# fresh profile, the same first boot `ntfsmac mount` ran before T16c. Prints the profile folder.
first_boot() {
  local work="$1" prefix home profile
  prefix="$work/prefix"
  home="$work/home"
  profile="$home/Library/Application Support/ntfsmac-cli"
  rm -rf "$work"
  mkdir -p "$prefix" "$profile" "$home/Library/Logs/ntfsmac-cli"
  NTFSMAC_SKIP_ROOT_CHECK=1 NTFSMAC_SKIP_RUNTIME_INIT=1 NTFSMAC_PREFIX="$prefix" \
    NTFSMAC_PATH_SYMLINK="$work/no-path-link/ntfsmac" NTFSMAC_TARGET_HOME="$home" \
    bash "$REPO_ROOT/install.sh" --no-path-link >&2 || stop "install.sh into the scratch prefix failed"
  NTFSMAC_PROFILE_DIR="$profile" NTFSMAC_LOG_DIR="$home/Library/Logs/ntfsmac-cli" "$prefix/bin/anylinuxfs" init >&2 \
    || stop "the first boot (anylinuxfs init) failed"
  printf '%s\n' "$profile"
}

main() {
  local from_cache="" out="$REPO_ROOT/vendor/guest" lock="$SCRIPT_DIR/guest.lock"
  local manifest="$SCRIPT_DIR/guest-manifest.txt" skip_trim=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --from-cache) from_cache="${2:?}"; shift 2 ;;
      --out) out="${2:?}"; shift 2 ;;
      --lock) lock="${2:?}"; shift 2 ;;
      --manifest) manifest="${2:?}"; shift 2 ;;
      --skip-verify-trim) skip_trim=1; shift ;;
      -h|--help) sed -n '2,22p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; return 0 ;;
      *) stop "unknown argument: $1" ;;
    esac
  done

  runtime_alpine_load || stop "could not load the runtime contract from sources.lock"
  local cache
  if [[ -n "$from_cache" ]]; then
    cache="$from_cache"
  else
    local profile
    profile="$(first_boot "${NTFSMAC_GUEST_BUILD_HOME:-${TMPDIR:-/tmp}/ntfsmac-guest-build}")"
    cache="$profile/$ALPINE_RUNTIME_BASE_DIR"
  fi
  [[ -d "$cache" && ! -L "$cache" ]] || stop "no guest cache at the expected path"

  # The cache must be exactly what runtime_alpine_cache_state calls "initialized" for this checkout.
  local home_like state
  home_like="$(mktemp -d "${TMPDIR:-/tmp}/build-guest-state.XXXXXX")"
  mkdir -p "$home_like/Library/Application Support"
  ln -s "$(cd "$cache/.." && pwd)" "$home_like/Library/Application Support/ntfsmac-cli"
  state="$(NTFSMAC_PRODUCT=cli runtime_alpine_cache_state "$home_like")"
  rm -rf "$home_like"
  [[ "$state" == initialized ]] || stop "the guest cache is not a complete guest for this runtime version (state: $state)"

  if [[ "$skip_trim" -ne 1 ]]; then
    "$REPO_ROOT/tests/live/verify-trim.sh" --rootfs "$cache/rootfs" || stop "verify-trim failed on the built guest"
  fi

  local packages
  packages="$(guest_manifest "$cache/rootfs")"
  [[ -n "$packages" ]] || stop "the guest has no installed packages"

  scrub_guest "$cache/rootfs"
  audit_guest_leaks "$cache/rootfs"
  fix_guest_times "$cache/rootfs.ver" "$cache/rootfs"
  mkdir -p "$out"
  local archive="$out/guest.tar.xz" tmp_archive
  tmp_archive="$(mktemp "$out/.guest.tar.xz.XXXXXX")"
  if ! /usr/bin/tar -c --xattrs --no-mac-metadata --uid 0 --gid 0 --uname root --gname root --exclude ./oci -f - -C "$cache" ./rootfs.ver ./rootfs \
      | drop_host_xattrs | /usr/bin/tar -c --xz -f "$tmp_archive" @-; then
    rm -f "$tmp_archive"
    stop "creating the guest archive failed"
  fi
  mv -f "$tmp_archive" "$archive"

  local sum
  sum="$(shasum -a 256 "$archive" | cut -d' ' -f1)"
  {
    echo "# build/guest.lock — written by build/build-guest.sh; do not edit by hand."
    echo "# The guest archive every release ships (vendor/guest/guest.tar.xz) and what it was built for."
    echo "GUEST_ARCHIVE=guest.tar.xz"
    echo "GUEST_ARCHIVE_SHA256=$sum"
    echo "GUEST_RUNTIME_VERSION=$ALPINE_RUNTIME_VERSION"
  } > "$lock"
  {
    echo "# build/guest-manifest.txt — packages in the shipped guest, written by build/build-guest.sh."
    echo "# runtime: $ALPINE_RUNTIME_VERSION"
    echo "# archive sha256: $sum"
    printf '%s\n' "$packages"
  } > "$manifest"
  echo "build-guest: wrote $(basename "$archive") ($(du -k "$archive" | cut -f1) KiB, sha256 $sum)" >&2
}

main "$@"
