#!/bin/bash
# build/update-tap.sh — point the khr898/ntfsmac tap at a new release (T22).
#
#   build/update-tap.sh --tap <tap checkout> --version <X.Y.BUILD> \
#     --cli <ntfsmac-cli-vVERSION.tar.gz> --dmg <ntfsmac-gui-vVERSION.dmg>
#
# Rewrites Formula/ntfsmac.rb (url, sha256; its version comes from the url) and Casks/ntfsmac.rb
# (version, sha256) from the exact files attached to the GitHub release. Checks the CLI tarball
# ships the bundled guest and not the GPL source bundle. Edits the tap checkout only: review,
# commit and push it yourself.
set -euo pipefail

usage() {
  echo "usage: build/update-tap.sh --tap <dir> --version <X.Y.BUILD> --cli <tarball> --dmg <dmg>" >&2
}

die() {
  echo "update-tap: HARD-STOP — $*" >&2
  exit 1
}

# replace_once <file> <regex> <replacement line> — the regex must match exactly one whole line.
replace_once() {
  local file="$1" regex="$2" line="$3" count
  count="$(grep -cE "$regex" "$file" || true)"
  [[ "$count" == 1 ]] || die "expected one line matching /$regex/ in $file, found $count"
  REPLACEMENT="$line" perl -0pi -e "s/^$regex\$/\$ENV{REPLACEMENT}/m" "$file"
}

main() {
  local tap="" version="" cli="" dmg=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --tap) tap="${2:-}"; shift 2 ;;
      --version) version="${2:-}"; shift 2 ;;
      --cli) cli="${2:-}"; shift 2 ;;
      --dmg) dmg="${2:-}"; shift 2 ;;
      *) usage; exit 1 ;;
    esac
  done
  [[ -n "$tap" && -n "$version" && -n "$cli" && -n "$dmg" ]] || { usage; exit 1; }

  [[ "$version" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)$ ]] || die "version must be MAJOR.MINOR.BUILD, got '$version'"
  local formula="$tap/Formula/ntfsmac.rb" cask="$tap/Casks/ntfsmac.rb"
  [[ -f "$formula" && -f "$cask" ]] || die "$tap has no Formula/ntfsmac.rb and Casks/ntfsmac.rb"
  [[ -f "$cli" && -f "$dmg" ]] || die "release artifacts not found"
  [[ "$(basename "$cli")" == "ntfsmac-cli-v$version.tar.gz" ]] || die "$(basename "$cli") is not the CLI tarball for $version"
  [[ "$(basename "$dmg")" == "ntfsmac-gui-v$version.dmg" ]] || die "$(basename "$dmg") is not the DMG for $version"

  # T16c: the release must carry the guest the first mount unpacks offline, and never the source bundle.
  local listing
  listing="$(tar -tzf "$cli")" || die "$cli is not a readable tarball"
  grep -qE '^(\./)?vendor/guest/guest\.tar\.xz$' <<<"$listing" || die "the CLI tarball has no bundled guest"
  grep -qE '^(\./)?build/guest\.lock$' <<<"$listing" || die "the CLI tarball has no build/guest.lock"
  if grep -qF 'ntfsmac-guest-source' <<<"$listing"; then
    die "the CLI tarball carries the guest source bundle; attach it to the release on its own"
  fi

  local cli_sha dmg_sha
  cli_sha="$(shasum -a 256 "$cli" | cut -d' ' -f1)"
  dmg_sha="$(shasum -a 256 "$dmg" | cut -d' ' -f1)"

  # Check every edit applies before changing anything, so a mismatch never leaves a half-updated tap.
  UPDATE_TAP_SCRATCH="$(mktemp -d)"
  trap 'rm -rf "$UPDATE_TAP_SCRATCH"' EXIT
  local scratch="$UPDATE_TAP_SCRATCH"
  cp "$formula" "$scratch/formula.rb"
  cp "$cask" "$scratch/cask.rb"
  replace_once "$scratch/formula.rb" '  url "https:\/\/github\.com\/khr898\/ntfsmac\/releases\/download\/[^"]*"' \
    "  url \"https://github.com/khr898/ntfsmac/releases/download/v$version/ntfsmac-cli-v$version.tar.gz\""
  # The url carries the full version, so brew audit --strict calls an explicit one redundant.
  perl -ni -e 'print unless /^  version "[^"]*"$/' "$scratch/formula.rb"
  replace_once "$scratch/formula.rb" '  sha256 "[0-9a-f]{64}"' "  sha256 \"$cli_sha\""
  replace_once "$scratch/cask.rb" '  version "[^"]*"' "  version \"$version\""
  replace_once "$scratch/cask.rb" '  sha256 "[0-9a-f]{64}"' "  sha256 \"$dmg_sha\""
  cp "$scratch/formula.rb" "$formula"
  cp "$scratch/cask.rb" "$cask"

  echo "update-tap: formula and cask now point at $version"
  echo "  CLI  $cli_sha  $(basename "$cli")"
  echo "  DMG  $dmg_sha  $(basename "$dmg")"
  echo "update-tap: review the diff in $tap, run its tests (bats tests), then commit and push it."
}

main "$@"
