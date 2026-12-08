#!/bin/bash
# cli/lib/vm-sizing.sh — ntfsmac's default microVM size (next_ver T17, maintainer decision D4).
#
# anylinuxfs has no per-mount vCPU/RAM flag: the only lever is the user's persistent
# `[krun] num_vcpus` / `ram_size_mib` in the product's config.toml (its profile folder, see
# runtime-alpine.sh), set with `anylinuxfs config`.
# ntfsmac applies its default without ever overriding a value the user chose:
#   - key absent              → it already means the upstream default; written only when ntfsmac's
#                               default differs from upstream's
#   - key equals what ntfsmac  → ntfsmac owns it (recorded in <profile>/ntfsmac-vm-sizing) and
#     wrote last                 may move it to a new ntfsmac default
#   - anything else           → the user's value; left alone
# LUKS/BitLocker mounts are raised to anylinuxfs's own 2560 MiB floor upstream; not handled here.

# PROVISIONAL (T17): equal to the upstream defaults (anylinuxfs settings.rs: 1 vCPU, 512 MiB),
# so nothing is written yet. Replace with the measured optimum from next_ver/perf/vm-sizing.md.
NTFSMAC_VM_DEFAULT_VCPUS="${NTFSMAC_VM_DEFAULT_VCPUS:-1}"
NTFSMAC_VM_DEFAULT_RAM_MIB="${NTFSMAC_VM_DEFAULT_RAM_MIB:-512}"
NTFSMAC_VM_UPSTREAM_VCPUS=1
NTFSMAC_VM_UPSTREAM_RAM_MIB=512

# vm_sizing_decide <current> <owned> <desired> <upstream> → prints "set" or "keep".
vm_sizing_decide() {
  local current="$1" owned="$2" desired="$3" upstream="$4"
  if [[ -z "$current" ]]; then
    [[ "$desired" == "$upstream" ]] && echo keep || echo set
  elif [[ -n "$owned" && "$current" == "$owned" && "$current" != "$desired" ]]; then
    echo set
  else
    echo keep
  fi
}

# vm_sizing_read_krun <config.toml> <key> — numeric value of <key> in the [krun] table, or nothing.
vm_sizing_read_krun() {
  [[ -f "$1" ]] || return 0
  awk -v key="$2" '
    /^[[:space:]]*\[/ { in_krun = ($0 ~ /^[[:space:]]*\[krun\][[:space:]]*$/); next }
    in_krun {
      line = $0; sub(/#.*/, "", line)
      if (match(line, "^[[:space:]]*" key "[[:space:]]*=")) {
        v = substr(line, RLENGTH + 1); gsub(/[[:space:]"]/, "", v)
        if (v ~ /^[0-9]+$/) print v
        exit
      }
    }' "$1"
}

# vm_sizing_describe <profile_dir> — "N vCPU, M MiB" as anylinuxfs will use it (unset keys = upstream).
vm_sizing_describe() {
  local config="$1/config.toml" vcpus ram
  vcpus="$(vm_sizing_read_krun "$config" num_vcpus)"
  ram="$(vm_sizing_read_krun "$config" ram_size_mib)"
  printf '%s vCPU, %s MiB\n' "${vcpus:-$NTFSMAC_VM_UPSTREAM_VCPUS}" "${ram:-$NTFSMAC_VM_UPSTREAM_RAM_MIB}"
}

# _vm_sizing_user_step <profile_dir> <anylinuxfs> <vcpus> <ram> <up_vcpus> <up_ram> — self-contained
# (runs under `sudo -u <owner> bash -c "$(declare -f ...)"` when called as root), so every read and
# write in the user's home happens as that user. Refuses symlinks; the marker is replaced atomically.
_vm_sizing_user_step() {
  local dir="$1" anylinuxfs="$2" want_vcpus="$3" want_ram="$4" up_vcpus="$5" up_ram="$6"
  local config="$dir/config.toml" marker="$dir/ntfsmac-vm-sizing"
  if [[ -L "$dir" || -L "$config" || -L "$marker" ]]; then
    echo "mount: not adjusting VM size — a symlink is in the ntfsmac settings folder" >&2
    return 1
  fi

  read_marker() {
    [[ -f "$marker" ]] || return 0
    awk -F= -v key="$1" '$1 == key && $2 ~ /^[0-9]+$/ { print $2; exit }' "$marker"
  }

  local cur_vcpus cur_ram own_vcpus own_ram
  cur_vcpus="$(vm_sizing_read_krun "$config" num_vcpus)"
  cur_ram="$(vm_sizing_read_krun "$config" ram_size_mib)"
  own_vcpus="$(read_marker num_vcpus)"
  own_ram="$(read_marker ram_size_mib)"

  local -a args=()
  local new_own_vcpus="$own_vcpus" new_own_ram="$own_ram"
  if [[ "$(vm_sizing_decide "$cur_vcpus" "$own_vcpus" "$want_vcpus" "$up_vcpus")" == "set" ]]; then
    args+=(--num-vcpus "$want_vcpus")
    new_own_vcpus="$want_vcpus"
  fi
  if [[ "$(vm_sizing_decide "$cur_ram" "$own_ram" "$want_ram" "$up_ram")" == "set" ]]; then
    args+=(--ram-size-mib "$want_ram")
    new_own_ram="$want_ram"
  fi
  [[ ${#args[@]} -gt 0 ]] || return 0

  NTFSMAC_PROFILE_DIR="$dir" "$anylinuxfs" config "${args[@]}" >/dev/null || return 1
  local tmp
  tmp="$(mktemp "$dir/ntfsmac-vm-sizing.XXXXXX")" || return 1
  {
    if [[ -n "$new_own_vcpus" ]]; then printf 'num_vcpus=%s\n' "$new_own_vcpus"; fi
    if [[ -n "$new_own_ram" ]]; then printf 'ram_size_mib=%s\n' "$new_own_ram"; fi
  } > "$tmp" && chmod 644 "$tmp" && mv -f "$tmp" "$marker" || { rm -f "$tmp"; return 1; }
}

# vm_sizing_apply <profile_dir> <anylinuxfs_bin> — best effort: a failure leaves the user's
# settings (or the upstream defaults) in place, it never blocks a mount. The profile folder must
# already exist (runtime_alpine_use_dirs creates it, owned by the user).
vm_sizing_apply() {
  local dir="$1" anylinuxfs="$2"
  [[ "$NTFSMAC_VM_DEFAULT_VCPUS" =~ ^[1-9][0-9]?$ && "$NTFSMAC_VM_DEFAULT_RAM_MIB" =~ ^[1-9][0-9]{2,5}$ ]] || return 1
  [[ -n "$dir" && -d "$dir" && ! -L "$dir" && -x "$anylinuxfs" ]] || return 1
  local -a step_args=("$dir" "$anylinuxfs" "$NTFSMAC_VM_DEFAULT_VCPUS" "$NTFSMAC_VM_DEFAULT_RAM_MIB" \
    "$NTFSMAC_VM_UPSTREAM_VCPUS" "$NTFSMAC_VM_UPSTREAM_RAM_MIB")
  local euid="${NTFSMAC_TEST_EUID:-${EUID:-$(id -u)}}"
  if [[ "$euid" -eq 0 ]]; then
    local owner
    owner="$(stat -f %Su "$dir" 2>/dev/null || true)"
    [[ "$owner" =~ ^[a-zA-Z0-9_.-]+$ && "$owner" != "root" ]] || return 1
    sudo -u "$owner" /bin/bash -c \
      "$(declare -f vm_sizing_decide vm_sizing_read_krun _vm_sizing_user_step); _vm_sizing_user_step \"\$@\"" \
      vm-sizing "${step_args[@]}"
  else
    _vm_sizing_user_step "${step_args[@]}"
  fi
}
