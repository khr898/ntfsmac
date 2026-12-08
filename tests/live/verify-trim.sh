#!/bin/bash
# tests/live/verify-trim.sh — checks a guest rootfs built by a trimmed ntfsmac after its first boot.
#
# Run as your own user after one mount has initialized the guest (no sudo needed). It reads the
# rootfs only; it never boots the VM or touches a drive. It prints guest-relative paths only.
#
#   tests/live/verify-trim.sh                 # the cache this checkout's runtime contract names
#   tests/live/verify-trim.sh --rootfs <dir>  # any rootfs directory
#
# Exit status: 0 when every check passes, 1 otherwise. The drive-level gate (NTFS, ext4, BitLocker,
# hot-unplug) stays manual; the checklist is printed at the end.

TRIM_REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." &>/dev/null && pwd)"
TRIM_SIZE_CEILING_KIB=30720
TRIM_FAILURES=0

trim_pass() { printf 'PASS  %s\n' "$1"; }
trim_fail() { printf 'FAIL  %s\n' "$1"; TRIM_FAILURES=$((TRIM_FAILURES + 1)); }

# Loads NTFSMAC_PRUNE_PATHS / NTFSMAC_PRUNE_KEEP from the prune the build embedded.
trim_load_lists() {
  # shellcheck source=../../build/lib/guest-prune.sh
  . "$TRIM_REPO_ROOT/build/lib/guest-prune.sh"
}

# Prints each guest path still matching a prune pattern.
trim_leftovers() {
  local root="$1" pattern path
  set -f
  for pattern in $NTFSMAC_PRUNE_PATHS; do
    set +f
    for path in "$root"$pattern; do
      if [[ -e "$path" || -L "$path" ]]; then printf '%s\n' "${path#"$root"}"; fi
    done
    set -f
  done
  set +f
}

# Prints each kept binary that is missing.
trim_missing_kept() {
  local root="$1" bin
  set -f
  for bin in $NTFSMAC_PRUNE_KEEP; do
    if [[ ! -e "$root$bin" && ! -L "$root$bin" ]]; then printf '%s\n' "$bin"; fi
  done
  set +f
}

# Prints "<guest path> needs <soname>" for every DT_NEEDED of the kept binaries (followed
# transitively) that no file in /lib or /usr/lib of the rootfs provides.
trim_unresolved_libs() {
  local root="$1"
  set -f
  # shellcheck disable=SC2086
  python3 -I - "$root" $NTFSMAC_PRUNE_KEEP <<'PYEOF'
import os, struct, sys
root, keep = sys.argv[1], sys.argv[2:]

def resolve(p):
    for _ in range(40):
        full = root + p
        if not os.path.islink(full):
            return p
        t = os.readlink(full)
        p = t if t.startswith("/") else os.path.normpath(os.path.join(os.path.dirname(p), t))
    return p

def needed(p):
    with open(root + p, "rb") as f:
        data = f.read()
    if data[:4] != b"\x7fELF" or data[4] != 2 or data[5] != 1:
        return []
    phoff, = struct.unpack_from("<Q", data, 0x20)
    phentsize, phnum = struct.unpack_from("<HH", data, 0x36)
    loads, dynamic = [], None
    for i in range(phnum):
        ptype, _, off, vaddr, _, filesz = struct.unpack_from("<IIQQQQ", data, phoff + i * phentsize)
        if ptype == 1:
            loads.append((vaddr, off, filesz))
        elif ptype == 2:
            dynamic = (off, filesz)
    if dynamic is None:
        return []
    def file_offset(vaddr):
        for start, off, size in loads:
            if start <= vaddr < start + size:
                return off + vaddr - start
        raise ValueError("unmapped address")
    entries, strtab = [], None
    for pos in range(dynamic[0], dynamic[0] + dynamic[1], 16):
        tag, val = struct.unpack_from("<qQ", data, pos)
        if tag == 0:
            break
        if tag == 1:
            entries.append(val)
        elif tag == 5:
            strtab = file_offset(val)
    names = []
    for off in entries:
        end = data.index(b"\0", strtab + off)
        names.append(data[strtab + off:end].decode())
    return names

seen, stack, problems = set(), [resolve(k) for k in keep], []
while stack:
    p = stack.pop()
    if p in seen or not os.path.isfile(root + p):
        continue
    seen.add(p)
    for soname in needed(p):
        for d in ("/lib", "/usr/lib"):
            if os.path.lexists(root + d + "/" + soname):
                stack.append(resolve(d + "/" + soname))
                break
        else:
            problems.append(f"{p} needs {soname}")
print("\n".join(sorted(problems)), end="\n" if problems else "")
PYEOF
  local status=$?
  set +f
  return "$status"
}

# True when the apk database records python3 as an empty virtual package (no files, no origin).
trim_python_is_virtual() {
  awk 'BEGIN { RS = ""; FS = "\n" }
       $0 ~ /(^|\n)P:python3(\n|$)/ { found = 1; if ($0 ~ /(^|\n)(o|R):/) real = 1 }
       END { exit !(found && !real) }' "$1/lib/apk/db/installed" 2>/dev/null
}

# trim_load_runtime — loads this checkout's runtime contract (ALPINE_RUNTIME_VERSION, cache path)
# into the current shell. Call it directly, never inside $(...): a subshell would drop the values.
trim_load_runtime() {
  # shellcheck source=../../build/lib/lock.sh
  source "$TRIM_REPO_ROOT/build/lib/lock.sh" || return 1
  # shellcheck source=../../cli/lib/runtime-alpine.sh
  source "$TRIM_REPO_ROOT/cli/lib/runtime-alpine.sh" || return 1
  runtime_alpine_load
}

trim_main() {
  local rootfs="" out
  while (( $# )); do
    case "$1" in
      --rootfs) rootfs="${2:-}"; shift 2 || { echo "verify-trim: --rootfs needs a directory" >&2; return 2; } ;;
      -h|--help) sed -n '2,11p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; return 0 ;;
      *) echo "verify-trim: unknown argument" >&2; return 2 ;;
    esac
  done

  local check_marker=0
  if [[ -z "$rootfs" ]]; then
    trim_load_runtime || { echo "verify-trim: could not derive the runtime cache" >&2; return 1; }
    rootfs="$(runtime_alpine_cache_path)/rootfs"
    check_marker=1
  fi
  if [[ ! -d "$rootfs" ]]; then
    echo "verify-trim: no guest rootfs yet — mount a drive once with this build, then re-run" >&2
    return 1
  fi
  trim_load_lists

  if (( check_marker )); then
    if [[ "$(tr -d '\r\n' < "$(dirname "$rootfs")/rootfs.ver" 2>/dev/null)" == "$ALPINE_RUNTIME_VERSION" ]]; then
      trim_pass "cache marker matches this build's guest profile ($NTFSMAC_GUEST_PROFILE)"
    else
      trim_fail "cache marker does not match this build's guest profile"
    fi
  fi

  out="$(trim_leftovers "$rootfs")"
  if [[ -z "$out" ]]; then
    trim_pass "every prune target is gone"
  elif [[ -d "$rootfs/usr/lib" ]] && compgen -G "$rootfs/usr/lib/python3*" >/dev/null; then
    trim_fail "prune did not run or was rolled back (python3 still present); $(wc -l <<< "$out" | tr -d ' ') targets remain"
  else
    trim_fail "prune targets remain: $(tr '\n' ' ' <<< "$out")"
  fi

  if [[ -e "$rootfs/.ntfsmac-prune" ]]; then
    trim_fail "staging directory /.ntfsmac-prune was left behind"
  else
    trim_pass "no staging directory left behind"
  fi

  out="$(trim_missing_kept "$rootfs")"
  if [[ -z "$out" ]]; then trim_pass "every binary the guest runs is present"; else trim_fail "missing: $(tr '\n' ' ' <<< "$out")"; fi

  if out="$(trim_unresolved_libs "$rootfs")" && [[ -z "$out" ]]; then
    trim_pass "every library the kept binaries link resolves"
  else
    trim_fail "unresolved libraries: ${out:-library scan failed}"
  fi

  if grep -qx '!python3-pyc' "$rootfs/etc/apk/world" 2>/dev/null && ! grep -qx 'P:python3-pycache-pyc0' "$rootfs/lib/apk/db/installed" 2>/dev/null; then
    trim_pass "apk accepted the !python3-pyc constraint; no bytecode package installed"
  else
    trim_fail "!python3-pyc constraint missing from the world file or the bytecode package was installed"
  fi

  # Download trim: reported, not failed — falling back to a full install is a supported outcome.
  if grep -q '/community$' "$rootfs/etc/apk/repositories" 2>/dev/null; then
    printf 'INFO  download trim: community repository still configured (custom packages, or not applied)\n'
  else
    printf 'INFO  download trim: community repository skipped\n'
  fi
  if trim_python_is_virtual "$rootfs"; then
    printf 'INFO  download trim: python3 satisfied by a virtual package (~9 MB not downloaded)\n'
  else
    printf 'INFO  download trim: apk installed the real python3 (fallback path; the prune removed it)\n'
  fi

  local kib
  kib="$(du -sk "$rootfs" | awk '{print $1}')"
  if (( kib <= TRIM_SIZE_CEILING_KIB )); then
    trim_pass "rootfs is $((kib / 1024)) MiB (ceiling $((TRIM_SIZE_CEILING_KIB / 1024)) MiB; untrimmed was ~80 MiB)"
  else
    trim_fail "rootfs is $((kib / 1024)) MiB, above the $((TRIM_SIZE_CEILING_KIB / 1024)) MiB ceiling"
  fi

  cat <<'EOF'

Manual drive gate (T16) — run each with this build before merging the trim branch:
  1. NTFS (ntfs-3g): ntfsmac mount <disk>, write + read back a file, ntfsmac unmount <disk>
  2. NTFS (ntfs3):   ntfsmac mount --fs-driver ntfs3 <disk>, same write/read/unmount
  3. ext4 drive:     mount, list files, unmount
  4. BitLocker:      mount with the recovery key, read a file, unmount
  5. Hot-unplug:     unplug a mounted drive; the Mac must not panic, the mount must clear
EOF
  (( TRIM_FAILURES == 0 ))
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  trim_main "$@"
fi
