#!/bin/bash
# cli/lib/install-tree-check.sh — before a sudo'd command runs anything else as root, make sure
# the tree it runs from can't have been modified by another local account (audit F6).
#
# This does not make a Homebrew install "safe": /opt/homebrew is owned by the user who installed
# Homebrew, so that user (or malware running as them) can still change what root runs — that is
# true of every sudo'd Homebrew tool and is documented in SECURITY.md. What it blocks is the
# cross-user case: a world-writable directory or file anywhere in the chain, a group-writable one
# whose group isn't wheel/admin, or a component owned by some third account.
#
# It is sourced first, so a tree whose lib dir is already writable could have this very file
# replaced; the check is defense-in-depth, not a trust anchor.
set -u

# _ntfsmac_tree_entry_bad <path> <allowed_uid> — 0 (bad) or 1 (fine). Follows symlinks: the target
# is what root executes. Owner must be root or allowed_uid; never other-writable; group-writable
# only for gid 0 (wheel) or 80 (admin).
_ntfsmac_tree_entry_bad() {
  local path="$1" allowed_uid="$2" owner group mode
  read -r owner group mode < <(/usr/bin/stat -L -f '%u %g %Lp' "$path" 2>/dev/null) || return 0
  [[ "$owner" == "0" || "$owner" == "$allowed_uid" ]] || return 0
  (( (8#$mode & 8#002) != 0 )) && return 0
  if (( (8#$mode & 8#020) != 0 )) && [[ "$group" != "0" && "$group" != "80" ]]; then
    return 0
  fi
  return 1
}

# ntfsmac_insecure_tree_component <commands_dir> <allowed_uid> [stop_at] — prints the first unsafe
# path and returns 1, or prints nothing and returns 0. Checks the commands dir and each ancestor up
# to / (or until stop_at, tests only), then the entries of the sibling lib/pf dirs and, for an
# installed layout (<prefix>/libexec/ntfsmac/commands), <prefix>/bin and <prefix>/libexec.
ntfsmac_insecure_tree_component() {
  local commands_dir allowed_uid="$2" stop_at="${3:-}" p entry
  commands_dir="$(cd -P -- "$1" 2>/dev/null && pwd)" || { printf '%s\n' "$1"; return 1; }

  p="$commands_dir"
  while :; do
    [[ -n "$stop_at" && "$p" == "$stop_at" ]] && break
    if _ntfsmac_tree_entry_bad "$p" "$allowed_uid"; then
      printf '%s\n' "$p"
      return 1
    fi
    [[ "$p" == "/" ]] && break
    p="$(dirname -- "$p")"
  done

  local -a dirs=("$commands_dir" "$commands_dir/../lib" "$commands_dir/../pf")
  if [[ "$commands_dir" == */libexec/ntfsmac/commands ]]; then
    local prefix="${commands_dir%/libexec/ntfsmac/commands}"
    dirs+=("$prefix/bin" "$prefix/libexec" "$prefix/libexec/ntfsmac")
  fi

  local dir
  for dir in "${dirs[@]}"; do
    [[ -d "$dir" ]] || continue
    dir="$(cd -P -- "$dir" && pwd)"
    if _ntfsmac_tree_entry_bad "$dir" "$allowed_uid"; then
      printf '%s\n' "$dir"
      return 1
    fi
    for entry in "$dir"/*; do
      [[ -e "$entry" ]] || continue
      if _ntfsmac_tree_entry_bad "$entry" "$allowed_uid"; then
        printf '%s\n' "$entry"
        return 1
      fi
    done
  done
  return 0
}

# ntfsmac_assert_tree_not_world_writable <commands_dir> — the call site for sudo'd commands. The
# invoking user (SUDO_UID, also set by the GUI helper) may own the tree (Homebrew); nobody else.
ntfsmac_assert_tree_not_world_writable() {
  local offending
  if ! offending="$(ntfsmac_insecure_tree_component "$1" "${SUDO_UID:-0}")"; then
    echo "ntfsmac: refusing to run as root — $offending can be modified by another account" >&2
    echo "  (it must be owned by root or by you, and not group/world-writable except by wheel/admin)." >&2
    echo "  Reinstall ntfsmac or fix the permissions, e.g.: sudo chmod go-w '$offending'" >&2
    return 1
  fi
}
