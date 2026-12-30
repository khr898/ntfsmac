#!/bin/bash
# cli/commands/unmount.sh — 2-unmount (PLAN.md §6).
#
# Safe-unmounts via `anylinuxfs unmount`, which tears down the host NFS mount and the
# microVM session itself (cmd_mount.rs run_unmount — already handles "no longer
# mounted"/"not mounted yet" as non-fatal warnings, not hangs). Never passes
# --wait-for-vm: synchronously waiting for VM process exit risks blocking on a
# wedged/dead VM — PLAN.md's Don't clause ("never block indefinitely on a dead mount").
# Removes only this mount's per-session PF enable token, anchor, and owned route after the
# unmount succeeds. A failed unmount keeps its protection intact.
set -u

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &>/dev/null && pwd)
# Audit F6: as root, refuse to run (or source anything else) from a tree another account can write.
# shellcheck source=../lib/install-tree-check.sh
source "$SCRIPT_DIR/../lib/install-tree-check.sh"
if [[ $EUID -eq 0 ]]; then ntfsmac_assert_tree_not_world_writable "$SCRIPT_DIR" || exit 1; fi
# shellcheck source=../lib/resolve-vendor-bin.sh
source "$SCRIPT_DIR/../lib/resolve-vendor-bin.sh"
# See cli/lib/nfs-mount.sh's identical line for why this isn't a bare "anylinuxfs" PATH lookup.
ANYLINUXFS_BIN="${NTFSMAC_ANYLINUXFS_BIN:-$(resolve_vendor_bin anylinuxfs || true)}"
# shellcheck source=../lib/list-drives.sh
source "$SCRIPT_DIR/../lib/list-drives.sh"
# shellcheck source=../lib/interactive-select.sh
source "$SCRIPT_DIR/../lib/interactive-select.sh"
# shellcheck source=../lib/security-transaction.sh
source "$SCRIPT_DIR/../lib/security-transaction.sh"

usage() {
  echo "usage: unmount.sh <device_or_mount_point>" >&2
}

# Inspect `anylinuxfs status` (stdout + stderr) for the exact target session without affecting
# sibling drives (e.g. disk5s1 vs disk5s10 vs disk5s2). Prints one of:
#   mounted | unmounted_running | not_yet_running | gone | unknown
unmount_instance_state() {
  local arg="$1" security_session="${2:-}"
  local tmp state="gone" line
  tmp="$(mktemp)" || { printf 'unknown\n'; return 0; }
  trap 'rm -f -- "$tmp"; trap - INT; kill -INT $$' INT
  trap 'rm -f -- "$tmp"; trap - TERM; kill -TERM $$' TERM
  if ! run_with_progress "${NTFSMAC_UNMOUNT_STATUS_TIMEOUT:-5}" 5 "unmount: checking session" "$tmp" \
    /bin/sh -c '"$1" status 2>&1' _ "$ANYLINUXFS_BIN"; then
    rm -f "$tmp"
    trap - INT TERM
    printf 'unknown\n'
    return 0
  fi

  local dev_arg=""
  if [[ "$arg" == /dev/* ]]; then
    dev_arg="$arg"
  elif [[ -n "$security_session" ]]; then
    dev_arg="/dev/${security_session}"
  fi

  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    if [[ -n "$dev_arg" && "$line" == "${dev_arg} on "* ]]; then
      state="mounted"
      break
    fi
    if [[ "$arg" == /Volumes/* && "$line" == *" on ${arg} ("* ]]; then
      state="mounted"
      break
    fi
    if [[ -n "$dev_arg" && "$line" == "Drive ${dev_arg} no longer mounted"* ]]; then
      state="unmounted_running"
    elif [[ -n "$dev_arg" && "$line" == "Drive ${dev_arg} not mounted yet"* ]]; then
      state="not_yet_running"
    fi
  done < "$tmp"

  rm -f "$tmp"
  trap - INT TERM
  printf '%s\n' "$state"
}

# Poll `unmount_instance_state` until the session disappears or `timeout_secs` elapses.
# Echoes the last observed state.
wait_for_session_gone() {
  local arg="$1" security_session="$2" timeout_secs="$3"
  local poll="${NTFSMAC_UNMOUNT_POLL_INTERVAL:-0.25}"
  local start=$SECONDS state="unknown"
  while true; do
    state="$(unmount_instance_state "$arg" "$security_session")"
    if [[ "$state" != "unmounted_running" && "$state" != "not_yet_running" ]]; then
      printf '%s\n' "$state"
      return 0
    fi
    if (( SECONDS - start >= timeout_secs )); then
      printf '%s\n' "$state"
      return 1
    fi
    sleep "$poll"
  done
}

cmd_unmount() {
  # Self-elevate via sudo so security teardown (releasing the PF token via pfctl -X,
  # flushing the PF child anchor, removing host routes, and clearing /var/run state)
  # has root privileges. Mirrors mount.sh and uninstall.sh.
  if [[ $EUID -ne 0 && "${NTFSMAC_SKIP_ROOT_CHECK:-}" != "1" ]]; then
    # `-k` with a command: ignore any cached sudo timestamp and don't create one (T12c), so
    # every privileged ntfsmac command prompts and the terminal keeps no 5-minute sudo window.
    exec sudo -k "$0" "$@"
  fi

  if [[ -z "$ANYLINUXFS_BIN" ]]; then
    echo "unmount: FATAL — anylinuxfs binary not found at any known install path (searched: $(resolve_vendor_bin_searched_prefixes)) (try reinstalling: sudo bash install.sh, or 'ntfsmac diagnose')" >&2
    return 1
  fi

  local target="${1:-}"

  # No target given: list what's actually mounted instead of just erroring on missing args.
  if [[ -z "$target" ]]; then
    local -a mount_points=() menu_lines=()
    local mp server
    local mounts_tmp
    mounts_tmp="$(mktemp)" || return 1
    trap 'rm -f -- "$mounts_tmp"; trap - INT; kill -INT $$' INT
    trap 'rm -f -- "$mounts_tmp"; trap - TERM; kill -TERM $$' TERM
    # Real exit status, not process substitution — see mount.sh's identical comment.
    # list_active_nfs_mounts() returns 1 (own clear message already printed) if `mount` itself
    # is wedged (a known real failure mode against an unresponsive NFS server).
    if ! list_active_nfs_mounts > "$mounts_tmp"; then
      rm -f "$mounts_tmp"
      trap - INT TERM
      return 1
    fi
    while IFS=$'\t' read -r mp server; do
      [[ -n "$mp" ]] || continue
      mount_points+=("$mp")
      menu_lines+=("$mp  ($server)")
    done < "$mounts_tmp"
    rm -f "$mounts_tmp"
    trap - INT TERM

    if [[ ${#mount_points[@]} -eq 0 ]]; then
      echo "unmount: nothing is currently mounted" >&2
      return 1
    fi

    echo "unmount: currently mounted:" >&2
    local i
    for i in "${!menu_lines[@]}"; do
      printf '  %d) %s\n' "$((i + 1))" "${menu_lines[$i]}" >&2
    done

    local choice
    choice="$(prompt_choice "${#mount_points[@]}")" || { echo "unmount: cancelled" >&2; return 1; }
    target="${mount_points[$((choice - 1))]}"
  fi

  # Accept either a validated bare device (diskNsM) or an already-resolved mount
  # point/path — anylinuxfs's own UnmountCmd accepts either. Mirrors
  # helper/HelperProtocol.swift's isValidUnmountTarget(): a bare arg must match the
  # L6 device regex, a path must live under /Volumes/ and not traverse. Anything else
  # (e.g. a typo'd subcommand like "help") is rejected here rather than handed to
  # anylinuxfs, which would otherwise report a fake "unmounted" success for garbage input.
  local arg="$target"
  if [[ "$target" =~ ^disk[0-9]+(s[0-9]+)?$ ]]; then
    arg="/dev/${target}"
  elif [[ "$target" == /Volumes/* && "$target" != *..* ]]; then
    arg="$target"
  else
    echo "unmount: invalid target '$target' (expected diskN, diskNsM, or /Volumes/<name>)" >&2
    return 1
  fi

  local security_session=""
  security_session="$(security_session_for_target "$target" 2>/dev/null)" || security_session=""

  # Bounded + heartbeated (NTFSMAC_UNMOUNT_TIMEOUT, default 60s): unmount should be fast, but a
  # wedged guest VM/NFS server must never leave the user staring at a silent blocked terminal.
  # outfile "-": anylinuxfs's own live output stays visible in real time, not buffered.
  use_product_dirs_for_anylinuxfs || return 1
  local unmount_rc=0
  run_with_progress "${NTFSMAC_UNMOUNT_TIMEOUT:-60}" 10 "unmount" - "$ANYLINUXFS_BIN" unmount "$arg" || unmount_rc=$?

  # Confirm both that the NFS share is actually detached (anylinuxfs's unmount_nfs_subdirs
  # swallows diskutil unmount failures) and that the session's VM daemon exited so the next
  # mount cannot collide with a still-held /dev/rdiskNsM flock (issue #32).
  local state stop_arg="$arg"
  [[ -n "$security_session" ]] && stop_arg="/dev/${security_session}"
  state="$(unmount_instance_state "$arg" "$security_session")"

  if [[ "$unmount_rc" -eq 0 && "$state" == "mounted" ]]; then
    echo "unmount: $target is still mounted (device may be busy)" >&2
    return 1
  fi

  if [[ "$state" == "unmounted_running" || "$state" == "not_yet_running" ]]; then
    state="$(wait_for_session_gone "$arg" "$security_session" "${NTFSMAC_UNMOUNT_WAIT_TIMEOUT:-8}")" || true
  fi

  if [[ "$state" == "unmounted_running" || "$state" == "not_yet_running" ]]; then
    run_with_progress "${NTFSMAC_STOP_TIMEOUT:-8}" 5 "unmount: stopping session" - \
      "$ANYLINUXFS_BIN" stop "$stop_arg" </dev/null || true
    state="$(wait_for_session_gone "$arg" "$security_session" "${NTFSMAC_UNMOUNT_STOP_WAIT_TIMEOUT:-2}")" || true
  fi

  # Only escalate to `stop --force` once confirmed NOT mounted: safe for the filesystem, and
  # scoped by exact target so sibling drives stay untouched.
  if [[ "$state" == "unmounted_running" || "$state" == "not_yet_running" ]]; then
    run_with_progress "${NTFSMAC_STOP_TIMEOUT:-8}" 5 "unmount: force-stopping session" - \
      "$ANYLINUXFS_BIN" stop --force "$stop_arg" </dev/null || true
    sleep "${NTFSMAC_UNMOUNT_POLL_INTERVAL:-0.25}"
    state="$(unmount_instance_state "$arg" "$security_session")"
  fi

  if [[ "$state" == "unmounted_running" || "$state" == "not_yet_running" ]]; then
    echo "unmount: failed to stop lingering VM session for $target (device may remain locked)" >&2
    return 1
  fi

  if [[ "$unmount_rc" -ne 0 ]]; then
    echo "unmount: failed to unmount $target" >&2
    return 1
  fi

  if [[ "$state" == "unknown" ]]; then
    echo "unmount: WARN — could not confirm VM session exit for $target" >&2
  fi

  if [[ -n "$security_session" ]]; then
    security_teardown_session "$security_session" || \
      echo "unmount: WARN — session security teardown failed (non-fatal)" >&2
  else
    # Do not flush a shared/global anchor when the target could not be mapped. Reconcile only
    # records proven stale by authoritative anylinuxfs status.
    security_reconcile >/dev/null || true
  fi

  echo "unmount: $target unmounted"
  return 0
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  cmd_unmount "$@"
fi
