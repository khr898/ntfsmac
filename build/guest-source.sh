#!/bin/bash
# build/guest-source.sh — the GPL source bundle for the shipped guest (T16c decision D-S1).
#
# The guest archive redistributes Alpine packages (GPL: bash, ntfs-3g, util-linux, cryptsetup,
# nfs-utils, ...), so every release attaches ntfsmac-guest-source-<ver>.tar next to the binaries
# (GPLv2 §3(a); no written offer). For each package origin in build/guest-manifest.txt it bundles:
#   aports/<repo>/<origin>/  Alpine's build recipe (APKBUILD + patches) for exactly that version
#   distfiles/<file>         every remote source the recipe lists, from Alpine's distfiles mirror
#                            (the copy Alpine built from), else from the recipe's own URL
#   SOURCES.txt              the aports commit used and the manifest it was built for
# Recipes come from the aports <major.minor>-stable branch at build time; the commit is recorded,
# and a recipe whose pkgver-rpkgrel differs from the guest is a HARD-STOP (rebuild the guest so
# the two match). Needs network: a local release step, run right after build/build-guest.sh.
#
#   build/guest-source.sh [--manifest <file>] [--out <tar>] [--aports <checkout>] [--alpine-branch vX.Y]
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &>/dev/null && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=lib/lock.sh
source "$SCRIPT_DIR/lib/lock.sh"

APORTS_URL="https://gitlab.alpinelinux.org/alpine/aports.git"
DISTFILES_URL="https://distfiles.alpinelinux.org/distfiles"

stop() { echo "guest-source: HARD-STOP — $*" >&2; exit 1; }

# recipe_eval <dir> — prints "<pkgver>-r<pkgrel>" then one source entry per line. APKBUILDs are
# plain sh that only set variables and define functions; they are read in a clean environment.
recipe_eval() {
  env -i PATH=/usr/bin:/bin CARCH=aarch64 CBUILD=aarch64-alpine-linux-musl CHOST=aarch64-alpine-linux-musl \
    /bin/sh -c 'cd "$1" && . ./APKBUILD >/dev/null 2>&1; printf "%s-r%s\n" "$pkgver" "$pkgrel"; for s in $source; do printf "%s\n" "$s"; done' \
    recipe "$1"
}

# fetch <file name> <upstream url> <dest dir> <alpine branch>
fetch() {
  local name="$1" url="$2" dest="$3" branch="$4"
  [[ -e "$dest/$name" ]] && return 0
  curl -fsSL --retry 2 -o "$dest/$name" "$DISTFILES_URL/$branch/$name" 2>/dev/null && return 0
  rm -f "$dest/$name"
  curl -fsSL --retry 2 -o "$dest/$name" "$url" 2>/dev/null && return 0
  rm -f "$dest/$name"
  return 1
}

main() {
  local manifest="$SCRIPT_DIR/guest-manifest.txt" out="" aports="" branch=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --manifest) manifest="${2:?}"; shift 2 ;;
      --out) out="${2:?}"; shift 2 ;;
      --aports) aports="${2:?}"; shift 2 ;;
      --alpine-branch) branch="${2:?}"; shift 2 ;;
      -h|--help) sed -n '2,17p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; return 0 ;;
      *) stop "unknown argument: $1" ;;
    esac
  done
  [[ -f "$manifest" ]] || stop "no guest manifest (run build/build-guest.sh first)"
  if [[ -z "$branch" ]]; then
    local tag
    tag="$(lock_get ALPINE_TAG)" || stop "ALPINE_TAG missing from sources.lock"
    branch="v$(cut -d. -f1-2 <<< "$tag")"
  fi
  [[ "$branch" =~ ^v[0-9]+\.[0-9]+$ ]] || stop "invalid Alpine branch: $branch"
  [[ -n "$out" ]] || out="$REPO_ROOT/vendor/guest/ntfsmac-guest-source.tar"

  # Global, not local: the EXIT trap runs after main returns.
  GUEST_SOURCE_STAGE="$(mktemp -d "${TMPDIR:-/tmp}/guest-source.XXXXXX")"
  trap 'rm -rf "$GUEST_SOURCE_STAGE"' EXIT
  local stage="$GUEST_SOURCE_STAGE"
  if [[ -z "$aports" ]]; then
    aports="$stage/aports-checkout"
    git clone -q --depth 1 --branch "${branch#v}-stable" "$APORTS_URL" "$aports" || stop "could not clone aports"
  fi
  local commit
  commit="$(git -C "$aports" rev-parse HEAD)" || stop "the aports folder is not a git checkout"

  mkdir -p "$stage/bundle/aports" "$stage/bundle/distfiles"
  local line pkg origin version dir repo recipe entry name url
  local -a seen=()
  while IFS= read -r line; do
    [[ -z "$line" || "$line" == \#* ]] && continue
    pkg="${line%% *}"
    origin="${line##*origin=}"
    [[ "$origin" =~ ^[A-Za-z0-9._+-]+$ ]] || stop "invalid origin in the manifest: $origin"
    [[ " ${seen[*]-} " == *" $origin "* ]] && continue
    seen+=("$origin")
    dir=""
    for repo in main community; do
      [[ -f "$aports/$repo/$origin/APKBUILD" ]] && { dir="$aports/$repo/$origin"; break; }
    done
    [[ -n "$dir" ]] || stop "aports has no recipe for $origin"

    recipe="$(recipe_eval "$dir")"
    version="$(head -n1 <<< "$recipe")"
    # The manifest line names a subpackage or the origin itself; both carry the origin's version.
    [[ "$pkg" == *"-$version" ]] || stop "$origin: aports has $version but the guest has $pkg (rebuild the guest)"
    mkdir -p "$stage/bundle/aports/$repo"
    cp -R "$dir" "$stage/bundle/aports/$repo/$origin"

    while IFS= read -r entry; do
      [[ "$entry" == *://* ]] || continue
      if [[ "$entry" == *::* ]]; then
        name="${entry%%::*}"; url="${entry#*::}"
      else
        url="$entry"; name="${url##*/}"
      fi
      [[ "$name" =~ ^[A-Za-z0-9._+~-]+$ ]] || stop "$origin: unsafe source file name: $name"
      fetch "$name" "$url" "$stage/bundle/distfiles" "$branch" || stop "$origin: could not fetch $name"
    done < <(tail -n +2 <<< "$recipe")
  done < "$manifest"

  {
    echo "ntfsmac guest source bundle"
    echo "aports: $APORTS_URL"
    echo "aports commit: $commit"
    echo "distfiles mirror: $DISTFILES_URL/$branch"
    echo
    cat "$manifest"
  } > "$stage/bundle/SOURCES.txt"

  mkdir -p "$(dirname "$out")"
  /usr/bin/tar -c --uid 0 --gid 0 --uname root --gname root -f "$out.tmp" -C "$stage/bundle" SOURCES.txt aports distfiles || { rm -f "$out.tmp"; stop "writing the bundle failed"; }
  mv -f "$out.tmp" "$out"
  echo "guest-source: wrote $(basename "$out") ($(du -k "$out" | cut -f1) KiB, aports $commit)" >&2
}

main "$@"
