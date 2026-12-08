#!/bin/bash
# cli/lib/resolve-vendor-bin.sh — locates a vendored binary (anylinuxfs,
# vmnet-helper, vmproxy) without relying on PATH. install.sh puts anylinuxfs at
# $PREFIX/bin and the rest at $PREFIX/libexec (install_binaries()); the homebrew tap
# Formula uses the same layout under $HOMEBREW_OPT_PREFIX. Neither the GUI's privileged
# helper (launchd daemon, minimal system PATH) nor a bare CLI invocation can be trusted to
# have $PREFIX/bin on PATH — same class of bug diagnose.sh's own resolve_bin() already
# guarded against; this is that logic extracted so nfs-mount.sh/list-drives.sh/unmount.sh
# stop duplicating (and risk drifting from) it.
set -u

RESOLVE_VENDOR_BIN_PREFIX="${NTFSMAC_PREFIX:-/usr/local/ntfsmac}"
RESOLVE_VENDOR_BIN_HOMEBREW_OPT_PREFIX="/opt/homebrew/opt/ntfsmac"

# Same-tree trust (issue #30). Both installers put this file at
# <prefix>/libexec/ntfsmac/lib/ and the binaries at <prefix>/{bin,libexec}. Under sudo, root is
# already executing <prefix>/libexec/ntfsmac/commands/*.sh and sourcing this lib dir, so trusting
# binaries from that same <prefix> grants nothing new — unlike PATH or a different prefix, which
# would. `cd -P` resolves symlinks (Homebrew opt/ -> Cellar/). Anywhere else (a repo checkout's
# cli/lib, a test copy) the layout check fails and SELF stays empty.
RESOLVE_VENDOR_BIN_LIB_DIR="$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" &>/dev/null && pwd)"
RESOLVE_VENDOR_BIN_SELF_PREFIX=""
if [[ "$(basename -- "$RESOLVE_VENDOR_BIN_LIB_DIR")" == "lib" \
   && "$(basename -- "$(dirname -- "$RESOLVE_VENDOR_BIN_LIB_DIR")")" == "ntfsmac" \
   && "$(basename -- "$(dirname -- "$(dirname -- "$RESOLVE_VENDOR_BIN_LIB_DIR")")")" == "libexec" ]]; then
  RESOLVE_VENDOR_BIN_SELF_PREFIX="$(cd -P -- "$RESOLVE_VENDOR_BIN_LIB_DIR/../../.." &>/dev/null && pwd)"
fi
# Test seam only: never honoured in a normal (root or not) run.
if [[ "${NTFSMAC_ALLOW_UNSAFE_PATH:-0}" == "1" && -n "${NTFSMAC_RESOLVER_SELF_PREFIX:-}" ]]; then
  RESOLVE_VENDOR_BIN_SELF_PREFIX="$NTFSMAC_RESOLVER_SELF_PREFIX"
fi

# resolve_vendor_bin_prefix_list — the prefixes searched for the current effective uid, one per
# line, empty entries skipped and duplicates removed (order preserved).
# Security review finding: when running as root (EUID == 0), only fixed root-owned prefixes plus
# the self tree are searched — never PATH or the generic homebrew opt prefix.
resolve_vendor_bin_prefix_list() {
  local effective_uid="${NTFSMAC_EFFECTIVE_UID:-$EUID}"
  # D8: an explicit NTFSMAC_PREFIX wins; otherwise this script's own install tree comes first, so
  # the GUI's runtime and a CLI install side by side never run each other's binaries.
  local first="$RESOLVE_VENDOR_BIN_SELF_PREFIX" second="$RESOLVE_VENDOR_BIN_PREFIX"
  if [[ -n "${NTFSMAC_PREFIX:-}" ]]; then
    first="$RESOLVE_VENDOR_BIN_PREFIX"
    second="$RESOLVE_VENDOR_BIN_SELF_PREFIX"
  fi
  local candidates
  if [[ $effective_uid -eq 0 && "${NTFSMAC_ALLOW_UNSAFE_PATH:-0}" != "1" ]]; then
    candidates=("$first" "$second")
  else
    candidates=("$first" "$second" "$RESOLVE_VENDOR_BIN_HOMEBREW_OPT_PREFIX")
  fi

  local seen=$'\n' candidate
  for candidate in "${candidates[@]}"; do
    [[ -z "$candidate" ]] && continue
    [[ "$seen" == *$'\n'"$candidate"$'\n'* ]] && continue
    seen="$seen$candidate"$'\n'
    printf '%s\n' "$candidate"
  done
}

# resolve_vendor_bin_searched_prefixes — the same list, comma-separated, for error messages.
resolve_vendor_bin_searched_prefixes() {
  local out="" prefix
  while IFS= read -r prefix; do
    out="${out}${out:+, }$prefix"
  done < <(resolve_vendor_bin_prefix_list)
  printf '%s\n' "$out"
}

# resolve_vendor_bin <name> — prints the resolved path and returns 0, or returns 1 with no
# output if the binary can't be found anywhere.
# Security review finding: when running as root (EUID == 0), PATH lookup is skipped. macOS sudo
# preserves the user's PATH by default, so checking PATH when running as root would allow an
# unprivileged user to execute arbitrary code as root by placing an anylinuxfs binary in their
# PATH. Tests opt in via NTFSMAC_ALLOW_UNSAFE_PATH=1.
resolve_vendor_bin() {
  local name="$1"
  local effective_uid="${NTFSMAC_EFFECTIVE_UID:-$EUID}"

  # Only check PATH if not running as root or if explicitly allowed by test harnesses
  if [[ $effective_uid -ne 0 || "${NTFSMAC_ALLOW_UNSAFE_PATH:-0}" == "1" ]]; then
    local on_path
    on_path="$(command -v "$name" 2>/dev/null)"
    if [[ -n "$on_path" ]]; then
      printf '%s\n' "$on_path"
      return 0
    fi
  fi

  local prefix sub candidate
  while IFS= read -r prefix; do
    for sub in bin libexec; do
      candidate="$prefix/$sub/$name"
      if [[ -x "$candidate" ]]; then
        printf '%s\n' "$candidate"
        return 0
      fi
    done
  done < <(resolve_vendor_bin_prefix_list)
  return 1
}
