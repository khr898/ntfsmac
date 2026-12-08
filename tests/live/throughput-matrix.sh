#!/bin/bash
# tests/live/throughput-matrix.sh — one-knob-at-a-time transfer-speed matrix (next_ver T18).
#
#   sudo tests/live/throughput-matrix.sh --disk diskXsY (--disposable | --safe-only) [--runs 3]
#        [--knobs K1,K6] [--parallel 4] [--k10-vcpus N] [--out FILE]
#
# --safe-only runs only the variants labelled "safe" (no async export, ntfs3, NFSv4 or actimeo) and
# is the only mode for a drive with data on it; writes stay in <volume>/ntfsmac-bench/.
# BENCH ONLY. Run the full matrix only against an NTFS drive you have marked as disposable:
# - K6 (async export) acknowledges writes before they reach the disk; K7 (ntfs3) is the opt-in
#   kernel driver. Either can lose data if the drive is unplugged mid-write.
# - Knobs ntfsmac doesn't expose yet are mounted by calling `anylinuxfs mount` directly with the
#   argv cli/lib/nfs-mount.sh builds plus the one variant. That path skips ntfsmac's PF/route
#   security transaction, so run the matrix with any VPN off and nothing else using the mount.
# - `soft` is never removed (the argv builder enforces it); `hard` is never added.
#
# Every variant: unmount → mount the variant → T14 single-stream workloads + the --parallel N
# workloads (T18b) × runs → unmount. Each run is one JSON line in --out. K1 rows above the host's
# performance-core count are skipped; K10 runs at --k10-vcpus (default: your current vCPU count). At the end the drive is remounted normally and the user's anylinuxfs
# vCPU/RAM settings are put back. Sourcing this file (bats) defines the functions only.
set -euo pipefail

MATRIX_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &>/dev/null && pwd)"
# shellcheck source=perf-measure.sh
source "$MATRIX_DIR/perf-measure.sh"

# Must match cli/lib/nfs-mount.sh exactly (the baseline variant is the real product argv).
MATRIX_BASE_NFS_OPTS="soft,nosuid,nodev,rsize=1048576,wsize=1048576,readahead=16"

matrix_die() {
  printf 'throughput-matrix: %s\n' "$1" >&2
  exit "${2:-2}"
}

# matrix_variants — one line per variant, tab-separated:
#   id  knob  class  vcpus  ntfsmac_args  nfs_overrides  export_opts  guest_opts  offloading  threads
# "-" = unset. Variants with no ntfsmac_args and any direct field set are mounted directly.
# K10 (guest nfsd threads, T18b): the patched anylinuxfs forwards NTFSMAC_NFSD_THREADS to the
# guest's entrypoint.sh as NFS_SERVER_THREAD_COUNT; unset, the guest starts one thread per vCPU.
matrix_variants() {
  local t=$'\t'
  local -a rows=(
    "base${t}baseline${t}safe${t}-${t}-${t}-${t}-${t}-${t}-${t}-"
    "vcpu1${t}K1${t}safe${t}1${t}-${t}-${t}-${t}-${t}-${t}-"
    "vcpu2${t}K1${t}safe${t}2${t}-${t}-${t}-${t}-${t}-${t}-"
    "vcpu4${t}K1${t}safe${t}4${t}-${t}-${t}-${t}-${t}-${t}-"
    "vcpu6${t}K1${t}safe${t}6${t}-${t}-${t}-${t}-${t}-${t}-"
    "vcpu8${t}K1${t}safe${t}8${t}-${t}-${t}-${t}-${t}-${t}-"
    "ra32${t}K2${t}safe${t}-${t}-${t}readahead=32${t}-${t}-${t}-${t}-"
    "ra64${t}K2${t}safe${t}-${t}-${t}readahead=64${t}-${t}-${t}-${t}-"
    "ra128${t}K2${t}safe${t}-${t}-${t}readahead=128${t}-${t}-${t}-${t}-"
    "rw512k${t}K3${t}safe${t}-${t}-${t}rsize=524288,wsize=524288${t}-${t}-${t}-${t}-"
    "rw256k${t}K3${t}safe${t}-${t}-${t}rsize=262144,wsize=262144${t}-${t}-${t}-${t}-"
    "vers4${t}K4${t}safe-ish${t}-${t}-${t}vers=4${t}-${t}-${t}-${t}-"
    "noatime${t}K5${t}safe${t}-${t}-${t}-${t}-${t}noatime${t}-${t}-"
    "big_writes${t}K5${t}safe${t}-${t}-${t}-${t}-${t}big_writes${t}-${t}-"
    "async${t}K6${t}risky${t}-${t}-${t}-${t}rw,async,no_subtree_check,no_root_squash,insecure${t}-${t}-${t}-"
    "ntfs3${t}K7${t}risky${t}-${t}--fs-driver ntfs3${t}-${t}-${t}-${t}-${t}-"
    "offload_off${t}K8${t}safe${t}-${t}-${t}-${t}-${t}-${t}disabled${t}-"
    "offload_on${t}K8${t}safe${t}-${t}-${t}-${t}-${t}-${t}enabled${t}-"
    "actimeo10${t}K9${t}safe-ish${t}-${t}-${t}actimeo=10${t}-${t}-${t}-${t}-"
    "nfsd1${t}K10${t}safe${t}-${t}-${t}-${t}-${t}-${t}-${t}1"
    "nfsd2${t}K10${t}safe${t}-${t}-${t}-${t}-${t}-${t}-${t}2"
    "nfsd4${t}K10${t}safe${t}-${t}-${t}-${t}-${t}-${t}-${t}4"
    "nfsd8${t}K10${t}safe${t}-${t}-${t}-${t}-${t}-${t}-${t}8"
    "nfsd16${t}K10${t}safe${t}-${t}-${t}-${t}-${t}-${t}-${t}16"
  )
  printf '%s\n' "${rows[@]}"
}

# matrix_select_variants knobs [safe_only] — variants whose knob is in the comma list (baseline
# always kept). With safe_only=1, only variants labelled "safe" (for a drive with data on it).
matrix_select_variants() {
  local knobs="$1" safe_only="${2:-0}"
  matrix_variants | awk -F'\t' -v knobs="$knobs" -v safe_only="$safe_only" '
    BEGIN { n = split(knobs, k, ","); for (i = 1; i <= n; i++) want[k[i]] = 1 }
    ($2 == "baseline" || knobs == "" || ($2 in want)) && (safe_only != 1 || $3 == "safe")'
}

# matrix_host_pcores — performance-core count (hw.perflevel0.physicalcpu); fails if not a number.
matrix_host_pcores() {
  local n="${NTFSMAC_BENCH_PCORES-$(/usr/sbin/sysctl -n hw.perflevel0.physicalcpu 2>/dev/null || true)}"
  [[ "$n" =~ ^[1-9][0-9]*$ ]] || return 1
  printf '%s\n' "$n"
}

# matrix_cap_vcpus max — drops K1 rows asking for more vCPUs than max (variants on stdin).
matrix_cap_vcpus() {
  awk -F'\t' -v max="$1" '!($2 == "K1" && $4 + 0 > max + 0)'
}

# matrix_thread_env threads — "NTFSMAC_NFSD_THREADS=N" for 1-99, nothing for "-", fails otherwise.
# The patched anylinuxfs applies the same 1-99 check before forwarding it to the guest.
matrix_thread_env() {
  [[ "$1" == "-" ]] && return 0
  [[ "$1" =~ ^[1-9][0-9]?$ ]] || return 1
  printf 'NTFSMAC_NFSD_THREADS=%s\n' "$1"
}

# matrix_ladder_pick — T18b ladder rule. stdin: "value metric..." lines, ascending value, medians
# ("null" = no data). Climb while the next value gains >= 10% on ANY metric that both values
# measured; print the value before the first step that doesn't (or the last value).
matrix_ladder_pick() {
  awk '
    { n++; val[n] = $1; nf[n] = NF; for (i = 2; i <= NF; i++) m[n, i] = $i }
    END {
      if (n == 0) exit 1
      pick = val[1]
      for (k = 1; k < n; k++) {
        gain = 0
        for (i = 2; i <= nf[k]; i++) {
          a = m[k, i]; b = m[k + 1, i]
          if (a !~ /^[0-9.]+$/ || b !~ /^[0-9.]+$/ || a + 0 <= 0) continue
          if (b / a >= 1.10) gain = 1
        }
        if (!gain) break
        pick = val[k + 1]
      }
      print pick
    }'
}

# matrix_merge_nfs_opts base overrides — overrides replace same-named keys; new keys are
# appended. `soft` is re-asserted and `hard` dropped whatever the overrides say.
matrix_merge_nfs_opts() {
  awk -v base="$1" -v over="$2" 'BEGIN {
    n = split(base, b, ","); for (i = 1; i <= n; i++) { key = b[i]; sub(/=.*/, "", key); order[++count] = key; val[key] = b[i] }
    m = split(over, o, ","); for (i = 1; i <= m; i++) {
      if (o[i] == "") continue
      key = o[i]; sub(/=.*/, "", key)
      if (!(key in val)) order[++count] = key
      val[key] = o[i]
    }
    if (!("soft" in val)) { order[++count] = "soft"; val["soft"] = "soft" }
    out = ""
    for (i = 1; i <= count; i++) { key = order[i]; if (key == "hard" || done[key]++) continue; out = out (out == "" ? "" : ",") val[key] }
    print out
  }'
}

# matrix_direct_argv disk nfs_overrides export_opts guest_opts offloading — anylinuxfs argv, one
# element per line. Starts from the exact nfs-mount.sh argv.
matrix_direct_argv() {
  local disk="$1" nfs_over="$2" export_opts="$3" guest_opts="$4" offloading="$5"
  [[ "$nfs_over" == "-" ]] && nfs_over=""
  printf '%s\n' mount "/dev/$disk" --net-helper vmnet --nfs-options "$(matrix_merge_nfs_opts "$MATRIX_BASE_NFS_OPTS" "$nfs_over")"
  [[ "$export_opts" != "-" ]] && printf '%s\n' --nfs-export-opts "$export_opts"
  [[ "$guest_opts" != "-" ]] && printf '%s\n' -o "$guest_opts"
  [[ "$offloading" != "-" ]] && printf '%s\n' --vmnet-offloading "$offloading"
  return 0
}

# matrix_median — median of numbers on stdin (one per line, "null" ignored), or "null".
matrix_median() {
  grep -E '^-?[0-9]+(\.[0-9]+)?$' | sort -n | awk '
    { v[NR] = $1 }
    END {
      if (NR == 0) { print "null"; exit }
      if (NR % 2) printf "%.1f\n", v[(NR + 1) / 2]
      else printf "%.1f\n", (v[NR / 2] + v[NR / 2 + 1]) / 2
    }'
}

matrix_user_home() {
  dscl . -read "/Users/$1" NFSHomeDirectory 2>/dev/null | sed -n 's/^NFSHomeDirectory:[[:space:]]*//p'
}

matrix_main() {
  local disk="" disposable=0 safe_only=0 runs=3 knobs="" parallel=4 k10_vcpus="" out=""
  local repo_root
  repo_root="$(cd -- "$MATRIX_DIR/../.." &>/dev/null && pwd)"
  out="$repo_root/next_ver/perf/throughput.jsonl"

  while (( $# )); do
    case "$1" in
      --disk) disk="${2-}"; shift 2 || matrix_die "--disk needs a value" ;;
      --runs) runs="${2-}"; shift 2 || matrix_die "--runs needs a value" ;;
      --knobs) knobs="${2-}"; shift 2 || matrix_die "--knobs needs a value" ;;
      --parallel) parallel="${2-}"; shift 2 || matrix_die "--parallel needs a value" ;;
      --k10-vcpus) k10_vcpus="${2-}"; shift 2 || matrix_die "--k10-vcpus needs a value" ;;
      --out) out="${2-}"; shift 2 || matrix_die "--out needs a value" ;;
      --disposable) disposable=1; shift ;;
      --safe-only) safe_only=1; shift ;;
      -h|--help) sed -n '2,20p' "${BASH_SOURCE[0]}"; exit 0 ;;
      *) matrix_die "unknown argument: $1" ;;
    esac
  done
  [[ "$disk" =~ ^disk[0-9]+(s[0-9]+)?$ ]] || matrix_die "invalid --disk (expected diskN or diskNsM)"
  [[ "$runs" =~ ^[1-9]$ ]] || matrix_die "invalid --runs (1-9)"
  [[ -z "$knobs" || "$knobs" =~ ^K[0-9]+(,K[0-9]+)*$ ]] || matrix_die "invalid --knobs (e.g. K1,K6)"
  if ! [[ "$parallel" =~ ^[1-9][0-9]?$ ]] || (( parallel > 16 )); then matrix_die "invalid --parallel (1-16)"; fi
  [[ -z "$k10_vcpus" || "$k10_vcpus" =~ ^[1-9]$ ]] || matrix_die "invalid --k10-vcpus (1-9)"
  (( disposable || safe_only )) || matrix_die "refusing to run without --disposable (this remounts the drive repeatedly and tries unsafe settings); use --safe-only on a drive with data on it"
  [[ "${NTFSMAC_BENCH_EUID:-$(id -u)}" -eq 0 ]] || matrix_die "run with sudo (every variant mounts, unmounts and purges caches)"
  local user="${SUDO_USER:-}"
  [[ "$user" =~ ^[a-zA-Z0-9_.-]+$ && "$user" != "root" ]] || matrix_die "run via sudo from your own account (SUDO_USER is needed to restore your anylinuxfs settings)"

  local home ntfsmac_bin anylinuxfs_bin
  home="$(matrix_user_home "$user")"
  [[ -n "$home" && -d "$home" ]] || matrix_die "cannot resolve the home folder of the invoking user"
  ntfsmac_bin="${NTFSMAC_BENCH_NTFSMAC_BIN:-$(command -v ntfsmac || true)}"
  [[ -x "$ntfsmac_bin" ]] || matrix_die "ntfsmac is not installed"
  # shellcheck source=../../cli/lib/resolve-vendor-bin.sh
  source "$repo_root/cli/lib/resolve-vendor-bin.sh"
  anylinuxfs_bin="${NTFSMAC_BENCH_ANYLINUXFS_BIN:-$(resolve_vendor_bin anylinuxfs || true)}"
  [[ -x "$anylinuxfs_bin" ]] || matrix_die "anylinuxfs not found"

  export NTFSMAC_PERF_ANYLINUXFS_CONFIG="$home/.anylinuxfs/config.toml"
  export NTFSMAC_PERF_PURGE_CMD="/usr/sbin/purge"
  local orig_vcpus orig_ram
  orig_vcpus="$(perf_krun_setting num_vcpus)"
  orig_ram="$(perf_krun_setting ram_size_mib)"

  local variants count pcores
  pcores="$(matrix_host_pcores)" || matrix_die "cannot read the host's performance-core count"
  k10_vcpus="${k10_vcpus:-${orig_vcpus:-1}}"
  variants="$(matrix_select_variants "$knobs" "$safe_only" | matrix_cap_vcpus "$pcores")"
  count="$(wc -l <<< "$variants" | tr -d ' ')"
  printf 'throughput-matrix: %s variants x %s runs — roughly %s minutes. Direct-mount variants skip the PF/route transaction; keep any VPN off.\n' \
    "$count" "$runs" $(( count * (runs * 4 + 1) )) >&2

  restore() {
    "$ntfsmac_bin" unmount "$disk" >/dev/null 2>&1 || true
    sudo -u "$user" HOME="$home" "$anylinuxfs_bin" config --num-vcpus "${orig_vcpus:-1}" --ram-size-mib "${orig_ram:-512}" >/dev/null 2>&1 || true
    "$ntfsmac_bin" mount "$disk" >/dev/null 2>&1 \
      || printf 'throughput-matrix: could not remount %s normally — run: ntfsmac mount %s\n' "$disk" "$disk" >&2
  }
  trap restore EXIT

  mkdir -p "$(dirname -- "$out")"
  local summary="" id knob class vcpus ntfsmac_args nfs_over export_opts guest_opts offloading threads
  while IFS=$'\t' read -r id knob class vcpus ntfsmac_args nfs_over export_opts guest_opts offloading threads; do
    [[ -n "$id" ]] || continue
    printf 'throughput-matrix: %s (%s, %s)\n' "$id" "$knob" "$class" >&2
    "$ntfsmac_bin" unmount "$disk" >/dev/null 2>&1 || true
    [[ "$knob" == "K10" ]] && vcpus="$k10_vcpus"
    sudo -u "$user" HOME="$home" "$anylinuxfs_bin" config --num-vcpus "${vcpus/#-/${orig_vcpus:-1}}" >/dev/null

    local -a argv=() thread_env=()
    local env_line
    env_line="$(matrix_thread_env "$threads")" || { printf 'throughput-matrix: %s has an invalid thread count; skipped\n' "$id" >&2; continue; }
    [[ -n "$env_line" ]] && thread_env=("$env_line")
    if [[ "$ntfsmac_args" != "-" || ( "$nfs_over" == "-" && "$export_opts" == "-" && "$guest_opts" == "-" && "$offloading" == "-" && "$threads" == "-" ) ]]; then
      local -a extra=()
      # shellcheck disable=SC2206 # fixed, space-separated flags from matrix_variants
      [[ "$ntfsmac_args" != "-" ]] && extra=($ntfsmac_args)
      if ! "$ntfsmac_bin" mount ${extra[@]+"${extra[@]}"} "$disk" >/dev/null; then
        printf 'throughput-matrix: %s failed to mount; skipped\n' "$id" >&2
        continue
      fi
    else
      while IFS= read -r arg; do argv+=("$arg"); done < <(matrix_direct_argv "$disk" "$nfs_over" "$export_opts" "$guest_opts" "$offloading")
      /usr/sbin/diskutil unmount "/dev/$disk" >/dev/null 2>&1 || true
      if ! /usr/bin/env HOME="$home" ${thread_env[@]+"${thread_env[@]}"} "$anylinuxfs_bin" "${argv[@]}" >/dev/null; then
        printf 'throughput-matrix: %s failed to mount; skipped\n' "$id" >&2
        continue
      fi
    fi

    local mount_point
    if ! mount_point="$(perf_find_mountpoint "$disk")"; then
      printf 'throughput-matrix: %s reported success but no NFS mount appeared; skipped\n' "$id" >&2
      continue
    fi

    local r metrics
    for ((r = 1; r <= runs; r++)); do
      metrics="$(perf_run_throughput "$mount_point")"$'\n'
      if ! metrics+="$(perf_run_parallel "$mount_point" "$parallel")"; then
        printf 'throughput-matrix: %s run %s: a parallel stream failed\n' "$id" "$r" >&2
      fi
      summary+="$(awk -v id="$id" '{ print id, $1, $2 }' <<< "$metrics")"$'\n'
      printf '{"schema":1,"variant":%s,"knob":%s,"class":%s,"run":%s,"disk":%s,"metrics":%s}\n' \
        "$(perf_json_string "$id")" "$(perf_json_string "$knob")" "$(perf_json_string "$class")" "$r" \
        "$(perf_json_string "$disk")" "$(perf_metrics_json <<< "$metrics")" >> "$out"
    done
  done <<< "$variants"

  printf '\n%-12s %8s %8s %9s %9s %8s %8s %9s %9s\n' "variant" "W MB/s" "R MB/s" "sm W f/s" "sm R f/s" \
    "pW MB/s" "pR MB/s" "psm W f/s" "psm R f/s" >&2
  local v metric row
  for v in $(awk '{ print $1 }' <<< "$summary" | awk '!seen[$0]++'); do
    row="$v"
    for metric in seq_write_mib_s seq_read_mib_s small_write_files_s small_read_files_s \
      par_seq_write_mib_s par_seq_read_mib_s par_small_write_files_s par_small_read_files_s; do
      row+=" $(awk -v v="$v" -v m="$metric" '$1 == v && $2 == m { print $3 }' <<< "$summary" | matrix_median)"
    done
    # shellcheck disable=SC2086 # row is space-separated numbers by construction
    printf '%-12s %8s %8s %9s %9s %8s %8s %9s %9s\n' $row >&2
  done
  printf '\nthroughput-matrix: results in %s (medians above; spread is in the per-run lines)\n' "$out" >&2
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  matrix_main "$@"
fi
