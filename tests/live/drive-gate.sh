#!/bin/bash
# tests/live/drive-gate.sh — the T16 drive gate for one drive, run by the maintainer as their own
# user. ntfsmac asks for the password at each mount/unmount (sudo -k by design).
#
#   tests/live/drive-gate.sh --disk diskXsY [--fs-driver ntfs-3g|ntfs3] [--mode rw|ro|unplug]
#
#   rw      mount, check the vmnet/soft transport, list the volume, write a 64 MiB file, unmount,
#           mount again (cold cache), check its sha256, remove it, unmount        (default)
#   ro      mount, check the transport, list the volume, read a few existing files, unmount
#   unplug  mount, start a large write, ask you to unplug mid-write; then check the Mac kept
#           running, I/O on the stale mount returns, and the mount clears by itself; ask you to
#           plug it back in, find it again (even if renumbered), remount, remove the partial file,
#           unmount
#
# Data rule: the gate writes only inside <mount point>/.ntfsmac-gate-<uuid>/ and removes only that
# folder (gate_remove_work_dir refuses any other path). Existing files are listed and read, never
# changed. Output: fixed result tokens and counts only — no volume label, mount path or file names.
set -uo pipefail

GATE_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &>/dev/null && pwd)"
# shellcheck source=perf-measure.sh
source "$GATE_DIR/perf-measure.sh"
set +e
GATE_FAILURES=0
GATE_UUID_RE='[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}'

gate_die() {
  printf 'drive-gate: %s\n' "$1" >&2
  exit "${2:-2}"
}

gate_result() {
  printf '%-5s %s\n' "$1" "$2"
  [[ "$1" == "FAIL" ]] && GATE_FAILURES=$((GATE_FAILURES + 1))
  return 0
}

# gate_work_dir_ok <mount point> <dir> — true only for <mount point>/.ntfsmac-gate-<UUID>.
gate_work_dir_ok() {
  local mp="$1" dir="$2" name
  [[ -n "$mp" && -n "$dir" && "$dir" == "$mp/"* ]] || return 1
  name="${dir#"$mp/"}"
  [[ "$name" =~ ^\.ntfsmac-gate-${GATE_UUID_RE}$ ]]
}

# gate_remove_work_dir <mount point> <dir> — removes the gate's own folder and nothing else.
gate_remove_work_dir() {
  gate_work_dir_ok "$1" "$2" || { echo "drive-gate: refusing to remove a path that is not the gate folder" >&2; return 1; }
  [[ -L "$2" ]] && { echo "drive-gate: refusing to remove a symlink" >&2; return 1; }
  rm -rf -- "$2"
}

gate_mount() {
  local -a args=(mount)
  [[ "$GATE_DRIVER" == "ntfs3" ]] && args+=(--fs-driver ntfs3)
  [[ "${GATE_MODE:-}" == "ro" ]] && args+=(--read-only)
  args+=("$GATE_DISK")
  "$GATE_NTFSMAC" "${args[@]}" >/dev/null
}

# A freshly mounted volume is often busy for a while (Finder opens a window on it and holds the
# directory while it lists it; seen live after a re-plug), so retry for up to ~45s.
gate_unmount() {
  local try
  for try in 1 2 3 4 5 6 7 8 9 10; do
    "$GATE_NTFSMAC" unmount "$GATE_DISK" >/dev/null 2>&1 && return 0
    (( try < 10 )) && sleep "${GATE_RETRY_DELAY:-5}"
  done
  return 1
}

# True once no NFS mount of $GATE_DISK is listed, polling for up to $1 seconds.
gate_wait_cleared() {
  local limit="$1" i
  for ((i = 0; i <= limit; i++)); do
    gate_mounted || return 0
    (( i < limit )) && sleep 1
  done
  return 1
}

# True if a directory listing of $1 finishes (with or without an error) within $2 seconds.
gate_io_returns() {
  local dir="$1" limit="$2" pid i
  "${GATE_LS:-/bin/ls}" -A "$dir" >/dev/null 2>&1 &
  pid=$!
  for ((i = 0; i < limit; i++)); do
    kill -0 "$pid" 2>/dev/null || { wait "$pid" 2>/dev/null; return 0; }
    sleep 1
  done
  kill "$pid" 2>/dev/null
  return 1
}

gate_mounted() {
  perf_find_mountpoint "$GATE_DISK" >/dev/null
}

gate_sha() {
  /usr/bin/shasum -a 256 "$1" 2>/dev/null | awk '{ print $1 }'
}

gate_transport() {
  if bash "$GATE_DIR/verify-nfs-transport.sh" >/dev/null 2>&1; then
    gate_result PASS "$GATE_DRIVER mount is vmnet-routed, private and soft"
  else
    gate_result FAIL "$GATE_DRIVER transport check (run tests/live/verify-nfs-transport.sh for detail)"
  fi
}

gate_list() {
  local mp="$1" n
  n="$(/bin/ls -A "$mp" 2>/dev/null | wc -l | tr -d ' ')"
  if [[ "$n" =~ ^[0-9]+$ ]] && (( n > 0 )); then
    gate_result PASS "$GATE_DRIVER lists the volume ($n top-level entries)"
  else
    gate_result FAIL "$GATE_DRIVER could not list the volume"
  fi
}

# gate_read_existing <mount point> — reads up to 5 existing regular files (first 8 MiB each) without
# opening them for writing.
gate_read_existing() {
  local mp="$1" f read=0 failed=0
  while IFS= read -r -d '' f; do
    (( read + failed < 5 )) || break
    if /bin/dd if="$f" of=/dev/null bs=1m count=8 2>/dev/null; then read=$((read + 1)); else failed=$((failed + 1)); fi
  done < <(/usr/bin/find "$mp" -maxdepth 3 -type f ! -path "*/.ntfsmac-gate-*" -print0 2>/dev/null)
  if (( read > 0 && failed == 0 )); then
    gate_result PASS "$GATE_DRIVER reads existing files ($read checked)"
  else
    gate_result FAIL "$GATE_DRIVER existing-file read ($read ok, $failed failed)"
  fi
}

gate_rw() {
  local mp work src sum_before sum_after
  gate_mount || { gate_result FAIL "$GATE_DRIVER mount"; return; }
  mp="$(perf_find_mountpoint "$GATE_DISK")" || { gate_result FAIL "$GATE_DRIVER mount reported success but no NFS mount"; return; }
  gate_result PASS "$GATE_DRIVER mount"
  gate_transport
  gate_list "$mp"
  work="$mp/.ntfsmac-gate-$(/usr/bin/uuidgen)"
  src="$(mktemp "${TMPDIR:-/tmp}/ntfsmac-gate-src.XXXXXX")"
  /bin/dd if=/dev/urandom of="$src" bs=1m count=64 2>/dev/null
  sum_before="$(gate_sha "$src")"
  if mkdir "$work" && cp "$src" "$work/test.bin" && /bin/sync; then
    gate_result PASS "$GATE_DRIVER writes 64 MiB into the gate folder"
  else
    gate_result FAIL "$GATE_DRIVER write"
  fi
  rm -f "$src"
  gate_unmount || gate_result FAIL "$GATE_DRIVER unmount"
  gate_mount || { gate_result FAIL "$GATE_DRIVER remount"; return; }
  mp="$(perf_find_mountpoint "$GATE_DISK")" || { gate_result FAIL "$GATE_DRIVER remount: no NFS mount"; return; }
  work="$mp/${work##*/}"
  sum_after="$(gate_sha "$work/test.bin")"
  if [[ -n "$sum_before" && "$sum_before" == "$sum_after" ]]; then
    gate_result PASS "$GATE_DRIVER cold read-back hash matches after remount"
  else
    gate_result FAIL "$GATE_DRIVER read-back hash"
  fi
  if gate_remove_work_dir "$mp" "$work" && [[ ! -e "$work" ]]; then
    gate_result PASS "$GATE_DRIVER removed only the gate folder"
  else
    gate_result FAIL "$GATE_DRIVER gate folder cleanup"
  fi
  if gate_unmount && ! gate_mounted; then
    gate_result PASS "$GATE_DRIVER unmount clears the mount"
  else
    gate_result FAIL "$GATE_DRIVER unmount"
  fi
}

gate_ro() {
  local mp
  gate_mount || { gate_result FAIL "$GATE_DRIVER mount"; return; }
  mp="$(perf_find_mountpoint "$GATE_DISK")" || { gate_result FAIL "$GATE_DRIVER mount reported success but no NFS mount"; return; }
  gate_result PASS "$GATE_DRIVER mount"
  gate_transport
  gate_list "$mp"
  gate_read_existing "$mp"
  if gate_unmount && ! gate_mounted; then
    gate_result PASS "$GATE_DRIVER unmount clears the mount"
  else
    gate_result FAIL "$GATE_DRIVER unmount"
  fi
}

# Print a >>> prompt and wait for Enter, first discarding anything typed while the previous step
# ran, so a stray Enter can't skip the unplug or re-plug. macOS bash 3.2 takes whole seconds only.
gate_prompt() {
  while read -r -t 1 _; do :; done
  printf '\n>>> %s ' "$1" >&2
  read -r _
}

gate_plist_key() {
  /usr/bin/plutil -extract "$1" raw -o - - 2>/dev/null
}

# A key that survives an unplug (the diskN number often doesn't): the partition UUID, or for an
# MBR partition macOS can't read (BitLocker), which has none, "size:<bytes>:<partition type>".
gate_disk_uuid() {
  local info uuid size content
  info="$(diskutil info -plist "/dev/$GATE_DISK" 2>/dev/null)" || return 1
  uuid="$(gate_plist_key DiskUUID <<< "$info")" || uuid=""
  if [[ -n "$uuid" ]]; then
    printf '%s\n' "$uuid"
    return 0
  fi
  size="$(gate_plist_key TotalSize <<< "$info")" || return 1
  content="$(gate_plist_key Content <<< "$info")" || return 1
  [[ -n "$size" && -n "$content" ]] || return 1
  printf 'size:%s:%s\n' "$size" "$content"
}

# The device id of the one external partition matching "size:<bytes>:<type>"; fails on none or
# more than one, so two identical drives are never mixed up.
gate_find_by_size() {
  local key="$1" id info found="" n=0
  for id in $(diskutil list -plist external 2>/dev/null | /usr/bin/plutil -extract AllDisks json -o - - 2>/dev/null | tr -d '[]"' | tr ',' ' '); do
    [[ "$id" =~ ^disk[0-9]+s[0-9]+$ ]] || continue
    info="$(diskutil info -plist "/dev/$id" 2>/dev/null)" || continue
    [[ "size:$(gate_plist_key TotalSize <<< "$info"):$(gate_plist_key Content <<< "$info")" == "$key" ]] || continue
    found="$id"
    n=$((n + 1))
  done
  (( n == 1 )) || return 1
  printf '%s\n' "$found"
}

# Wait up to $2 seconds for the volume with key $1 (from gate_disk_uuid) to come back after a
# re-plug and point GATE_DISK at its (possibly new) device id.
gate_wait_for_volume() {
  local uuid="$1" limit="$2" i id
  for ((i = 0; i <= limit; i++)); do
    if [[ "$uuid" == size:* ]]; then
      id="$(gate_find_by_size "$uuid")" || id=""
    else
      id="$(diskutil info -plist "$uuid" 2>/dev/null | gate_plist_key DeviceIdentifier)" || id=""
    fi
    if [[ -n "$id" ]]; then
      [[ "$id" =~ ^disk[0-9]+(s[0-9]+)?$ ]] || return 1
      GATE_DISK="$id"
      return 0
    fi
    (( i < limit )) && sleep 1
  done
  return 1
}

gate_unplug() {
  local mp work writer uuid
  gate_mount || { gate_result FAIL "$GATE_DRIVER mount"; return; }
  mp="$(perf_find_mountpoint "$GATE_DISK")" || { gate_result FAIL "$GATE_DRIVER mount reported success but no NFS mount"; return; }
  gate_transport
  uuid="$(gate_disk_uuid)" || uuid=""
  [[ -n "$uuid" ]] || { gate_result FAIL "could not identify $GATE_DISK well enough to find it after a re-plug"; gate_unmount; return; }
  work="$mp/.ntfsmac-gate-$(/usr/bin/uuidgen)"
  mkdir "$work" || { gate_result FAIL "$GATE_DRIVER could not create the gate folder"; return; }
  /bin/dd if=/dev/zero of="$work/big.bin" bs=1m count=4096 2>/dev/null &
  writer=$!
  sleep 3
  gate_prompt "A 4 GiB write is running. UNPLUG the drive now, then press Enter."
  wait "$writer" 2>/dev/null
  gate_result PASS "the Mac kept running through the unplug (no panic)"
  # anylinuxfs (build/lib/patch-unplug-watch.sh) watches the source partition and force-unmounts
  # the stale share itself, then stops the VM. I/O on the dead mount must also return, not hang.
  if gate_io_returns "$mp" 90; then
    gate_result PASS "I/O on the stale mount returns instead of hanging"
  else
    gate_result FAIL "I/O on the stale mount still blocked after 90s"
  fi
  if gate_wait_cleared 60; then
    gate_result PASS "the stale mount cleared by itself"
  else
    gate_result FAIL "the stale mount was still listed 60s after the unplug"
    "$GATE_NTFSMAC" unmount "$mp" >/dev/null 2>&1 || true
  fi
  gate_prompt "PLUG the drive back in, wait for it to appear, then press Enter."
  gate_wait_for_volume "$uuid" 60 || { gate_result FAIL "the volume did not reappear within 60s of the re-plug"; return; }
  printf 'drive-gate: re-plugged volume is %s\n' "$GATE_DISK"
  gate_mount || { gate_result FAIL "$GATE_DRIVER remount after re-plug"; return; }
  mp="$(perf_find_mountpoint "$GATE_DISK")" || { gate_result FAIL "$GATE_DRIVER remount: no NFS mount"; return; }
  gate_result PASS "$GATE_DRIVER remounts after re-plug"
  gate_list "$mp"
  work="$mp/${work##*/}"
  if [[ ! -e "$work" ]] || gate_remove_work_dir "$mp" "$work"; then
    gate_result PASS "removed the partial file (gate folder only)"
  else
    gate_result FAIL "gate folder cleanup after re-plug"
  fi
  if gate_unmount && ! gate_mounted; then
    gate_result PASS "$GATE_DRIVER unmount clears the mount"
  else
    gate_result FAIL "$GATE_DRIVER unmount"
  fi
}

gate_main() {
  GATE_DISK="" GATE_DRIVER="ntfs-3g"
  local mode="rw"
  while (( $# )); do
    case "$1" in
      --disk) GATE_DISK="${2-}"; shift 2 || gate_die "--disk needs a value" ;;
      --fs-driver) GATE_DRIVER="${2-}"; shift 2 || gate_die "--fs-driver needs a value" ;;
      --mode) mode="${2-}"; shift 2 || gate_die "--mode needs a value" ;;
      -h|--help) sed -n '2,19p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; return 0 ;;
      *) gate_die "unknown argument: $1" ;;
    esac
  done
  [[ "$GATE_DISK" =~ ^disk[0-9]+(s[0-9]+)?$ ]] || gate_die "invalid --disk (expected diskN or diskNsM)"
  [[ "$GATE_DRIVER" == "ntfs-3g" || "$GATE_DRIVER" == "ntfs3" ]] || gate_die "invalid --fs-driver (ntfs-3g or ntfs3)"
  [[ "$mode" == "rw" || "$mode" == "ro" || "$mode" == "unplug" ]] || gate_die "invalid --mode (rw, ro or unplug)"
  [[ "${NTFSMAC_GATE_EUID:-$(id -u)}" -ne 0 ]] || gate_die "run as your user, not root (ntfsmac asks for the password itself)"
  if [[ -z "${NTFSMAC_GATE_NTFSMAC_BIN:-}" ]]; then
    # Two installs (e.g. an old Homebrew formula and install.sh's /usr/local/bin) would silently
    # gate whichever comes first on PATH, so make the user pick one.
    local found
    found="$(type -ap ntfsmac | while IFS= read -r p; do realpath "$p"; done | sort -u | wc -l | tr -d ' ')"
    (( found <= 1 )) || gate_die "more than one ntfsmac is on PATH; set NTFSMAC_GATE_NTFSMAC_BIN to the one to test"
  fi
  GATE_NTFSMAC="${NTFSMAC_GATE_NTFSMAC_BIN:-$(command -v ntfsmac || true)}"
  [[ -x "$GATE_NTFSMAC" ]] || gate_die "ntfsmac is not installed"
  printf 'drive-gate: using %s\n' "$GATE_NTFSMAC"
  gate_mounted && gate_die "$GATE_DISK is already mounted by ntfsmac; unmount it first"

  GATE_MODE="$mode"
  printf 'drive-gate: %s, %s, mode %s\n' "$GATE_DISK" "$GATE_DRIVER" "$mode"
  case "$mode" in
    rw) gate_rw ;;
    ro) gate_ro ;;
    unplug) gate_unplug ;;
  esac
  printf '\ndrive-gate: %s failure(s)\n' "$GATE_FAILURES"
  (( GATE_FAILURES == 0 ))
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  gate_main "$@"
fi
