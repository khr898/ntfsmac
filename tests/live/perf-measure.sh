#!/bin/bash
# tests/live/perf-measure.sh — reproducible performance/footprint measurement for one ntfsmac
# NFS mount (next_ver T14). One run = one JSON line appended to --out, plus a human summary.
#
# Privacy: output names the device id (diskXsY) only. No volume label, mount path, serial number,
# IP address, interface name, hostname or username is recorded or printed.
# Safety: no network access, no PF/route changes. Throughput files are written only under
# <mountpoint>/ntfsmac-bench/run-<uuid>/ and removed afterwards (ntfsmac-bench/ too, if this run made it). Nothing is formatted or repaired.
#
# Sourcing this file (bats) defines the functions without running main.
set -euo pipefail

PERF_SCHEMA=1
PERF_MIN_FREE_KIB=$((3 * 1024 * 1024))
# Executable basenames that belong to ntfsmac. The libkrun VM runs inside the anylinuxfs process,
# so its RSS is the guest memory the VM has touched.
PERF_PROCESS_NAMES="anylinuxfs vmnet-helper gvproxy vmproxy ntfsmac-gui com.khr898.ntfsmac.helper"

perf_die() {
  printf 'perf-measure: %s\n' "$1" >&2
  exit "${2:-2}"
}

perf_usage() {
  cat <<'USAGE'
Usage: tests/live/perf-measure.sh --disk diskXsY --scenario NAME [options]

  --disk diskXsY        device that ntfsmac has mounted over NFS (required)
  --scenario NAME       label for this run, [A-Za-z0-9_-], max 40 chars (required)
  --duration SECONDS    idle sampling window, 1-3600 (default 120)
  --interval SECONDS    process sampling interval, 1-10 (default 1)
  --throughput          also run the sequential and small-file workloads (needs 3 GiB free)
  --parallel N          also run N concurrent writers/readers and N concurrent small-file
                        extracts (2 GiB / N and 5,000 / N each), aggregate rates (1-16)
  --remount             also time `ntfsmac unmount` + `ntfsmac mount` (asks for a password)
  --out FILE            JSON lines file (default next_ver/perf/runs.jsonl)
  -h, --help            this text
USAGE
}

# perf_validate_parallel n — exits 2 unless n is 1-16.
perf_validate_parallel() {
  if ! [[ "$1" =~ ^[1-9][0-9]?$ ]] || (( $1 > 16 )); then
    perf_die "invalid --parallel (1-16 streams)"
  fi
}

# perf_validate_args disk scenario duration interval — exits 2 on the first bad value.
perf_validate_args() {
  local disk="$1" scenario="$2" duration="$3" interval="$4"
  [[ "$disk" =~ ^disk[0-9]+(s[0-9]+)?$ ]] || perf_die "invalid --disk (expected diskN or diskNsM)"
  [[ "$scenario" =~ ^[A-Za-z0-9_-]{1,40}$ ]] || perf_die "invalid --scenario (use [A-Za-z0-9_-], max 40)"
  if ! [[ "$duration" =~ ^[0-9]+$ ]] || (( duration < 1 || duration > 3600 )); then
    perf_die "invalid --duration (1-3600 seconds)"
  fi
  if ! [[ "$interval" =~ ^[0-9]+$ ]] || (( interval < 1 || interval > 10 )); then
    perf_die "invalid --interval (1-10 seconds)"
  fi
}

# perf_validate_workload — exits 2 unless the NTFSMAC_PERF_SEQ_MIB / NTFSMAC_PERF_SMALL_COUNT
# overrides (smaller workloads for slow drives such as USB sticks) are positive integers.
perf_validate_workload() {
  local name value
  for name in NTFSMAC_PERF_SEQ_MIB NTFSMAC_PERF_SMALL_COUNT; do
    value="${!name-}"
    [[ -z "$value" || "$value" =~ ^[1-9][0-9]{0,5}$ ]] || perf_die "invalid $name (positive integer)"
  done
}

# perf_workload_json throughput parallel — the workload size a run used, or null for idle runs,
# so runs with different sizes are never compared by mistake.
perf_workload_json() {
  if (( $1 == 0 && $2 == 0 )); then printf 'null'; return; fi
  printf '{"seq_mib":%s,"small_count":%s,"parallel":%s}' "${NTFSMAC_PERF_SEQ_MIB:-2048}" \
    "${NTFSMAC_PERF_SMALL_COUNT:-5000}" "$( (( $2 )) && printf '%s' "$2" || printf 'null')"
}

# perf_find_mountpoint disk — prints the mount point of the ntfsmac NFS mount for that device, or
# returns 1. ntfsmac mounts are served by `<disk>.local` (optionally `<disk>-N.local`); a mount
# point that only looks similar, or a non-NFS mount, is refused.
perf_find_mountpoint() {
  local disk="$1" output line source host mount_point
  output="${NTFSMAC_PERF_MOUNT_OUTPUT-$(/sbin/mount -t nfs 2>/dev/null || true)}"
  while IFS= read -r line; do
    [[ "$line" == *" on "* ]] || continue
    source="${line%% on *}"
    host="${source%%:*}"
    [[ "$host" =~ ^${disk}(-[0-9]+)?\.local$ ]] || continue
    mount_point="${line#* on }"
    [[ "$mount_point" == *" (nfs"* ]] || continue
    printf '%s\n' "${mount_point%% (nfs*}"
    return 0
  done <<< "$output"
  return 1
}

# perf_free_kib mountpoint — available KiB on the volume.
perf_free_kib() {
  local df_output
  df_output="${NTFSMAC_PERF_DF_OUTPUT-$(/bin/df -k "$1" 2>/dev/null || true)}"
  awk 'NR == 2 { print $4; found = 1 } END { if (!found) print 0 }' <<< "$df_output"
}

# perf_ps_snapshot — "pid rss_kib cpu_pct name" for every ntfsmac process (name = basename).
perf_ps_snapshot() {
  local ps_bin="${NTFSMAC_PERF_PS_BIN:-/bin/ps}"
  "$ps_bin" -axo pid=,rss=,%cpu=,comm= 2>/dev/null | awk -v names="$PERF_PROCESS_NAMES" '
    BEGIN { n = split(names, list, " "); for (i = 1; i <= n; i++) wanted[list[i]] = 1 }
    {
      comm = $4
      for (i = 5; i <= NF; i++) comm = comm " " $i
      sub(/.*\//, "", comm)
      if (comm in wanted) print $1, $2, $3, comm
    }'
}

# perf_aggregate — reads "<sample_index> pid rss_kib cpu name" lines on stdin and prints one
# "name max_rss_kib mean_rss_kib mean_cpu pids" line per process name. RSS/CPU are summed across
# same-named processes within a sample, then max/mean are taken over the samples where the name was
# present. `pids` counts distinct PIDs seen (for anylinuxfs: VM/list process starts).
perf_aggregate() {
  awk '
    {
      key = $5 SUBSEP $1
      if (!(key in seen_sample)) { seen_sample[key] = 1; samples[$5]++ }
      rss[key] += $3; cpu[key] += $4
      if (!(($5, $2) in seen_pid)) { seen_pid[$5, $2] = 1; pids[$5]++ }
      names[$5] = 1
    }
    END {
      for (k in rss) {
        split(k, part, SUBSEP)
        name = part[1]
        total_rss[name] += rss[k]; total_cpu[name] += cpu[k]
        if (rss[k] > max_rss[name]) max_rss[name] = rss[k]
      }
      for (name in names) {
        printf "%s %d %d %.1f %d\n", name, max_rss[name], total_rss[name] / samples[name],
          total_cpu[name] / samples[name], pids[name]
      }
    }' | sort
}

# perf_json_string value — JSON string literal (quotes, backslashes and control chars escaped).
perf_json_string() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\n'/\\n}"
  s="${s//$'\r'/\\r}"
  s="${s//$'\t'/\\t}"
  s="$(printf '%s' "$s" | LC_ALL=C tr -d '\000-\037')"
  printf '"%s"' "$s"
}

# perf_json_number value — the value if it is a plain number, else null.
perf_json_number() {
  if [[ "$1" =~ ^-?[0-9]+(\.[0-9]+)?$ ]]; then printf '%s' "$1"; else printf 'null'; fi
}

# perf_processes_json — aggregate lines on stdin → JSON object keyed by process name.
perf_processes_json() {
  local name max_rss mean_rss mean_cpu pids first=1
  printf '{'
  while read -r name max_rss mean_rss mean_cpu pids; do
    [[ -n "$name" ]] || continue
    (( first )) || printf ','
    first=0
    printf '%s:{"max_rss_kib":%s,"mean_rss_kib":%s,"mean_cpu_pct":%s,"pids":%s}' \
      "$(perf_json_string "$name")" "$(perf_json_number "$max_rss")" \
      "$(perf_json_number "$mean_rss")" "$(perf_json_number "$mean_cpu")" "$(perf_json_number "$pids")"
  done
  printf '}'
}

# perf_parse_footprint — "Footprint: 123 MB" (footprint -p output on stdin) → KiB, or nothing.
perf_parse_footprint() {
  awk '
    match($0, /[Ff]ootprint: *[0-9.]+ *[KMG]B/) {
      s = substr($0, RSTART, RLENGTH); sub(/[Ff]ootprint: */, "", s)
      value = s + 0; unit = s; sub(/^[0-9.]+ */, "", unit)
      if (unit == "KB") kib = value; else if (unit == "MB") kib = value * 1024; else kib = value * 1048576
      printf "%d\n", kib; exit
    }'
}

perf_footprint_kib() {
  local pid="$1" footprint_bin="${NTFSMAC_PERF_FOOTPRINT_BIN:-/usr/bin/footprint}"
  [[ -n "$pid" && -x "$footprint_bin" ]] || return 0
  "$footprint_bin" -p "$pid" 2>/dev/null | perf_parse_footprint || true
}

# perf_krun_setting key — value of [krun] <key> in ~/.anylinuxfs/config.toml, or nothing.
perf_krun_setting() {
  local key="$1" config="${NTFSMAC_PERF_ANYLINUXFS_CONFIG:-$HOME/.anylinuxfs/config.toml}"
  [[ -r "$config" ]] || return 0
  awk -v key="$key" '
    /^[[:space:]]*\[/ { in_krun = ($0 ~ /^[[:space:]]*\[krun\][[:space:]]*$/); next }
    in_krun {
      line = $0; sub(/#.*/, "", line)
      if (match(line, "^[[:space:]]*" key "[[:space:]]*=")) {
        value = substr(line, RLENGTH + 1); gsub(/[[:space:]"]/, "", value); print value; exit
      }
    }' "$config"
}

# perf_now_ms — wall clock in milliseconds (perl ships with macOS; date +%N does not exist there).
perf_now_ms() {
  /usr/bin/perl -MTime::HiRes=time -e 'printf "%d\n", time() * 1000'
}

# perf_mib_per_s bytes elapsed_ms — throughput with one decimal, or null when elapsed is 0.
perf_mib_per_s() {
  awk -v b="$1" -v ms="$2" 'BEGIN { if (ms <= 0) print "null"; else printf "%.1f\n", (b / 1048576) / (ms / 1000) }'
}

# perf_files_per_s count elapsed_ms — files per second with one decimal, or null when elapsed is 0.
perf_files_per_s() {
  awk -v n="$1" -v ms="$2" 'BEGIN { if (ms <= 0) print "null"; else printf "%.1f\n", n / (ms / 1000) }'
}

# perf_split_counts total n — n integer shares of total, one per line; the remainder goes one each
# to the first streams, so the shares always add up to total.
perf_split_counts() {
  awk -v total="$1" -v n="$2" 'BEGIN {
    base = int(total / n); extra = total - base * n
    for (i = 0; i < n; i++) print base + (i < extra ? 1 : 0)
  }'
}

# perf_wait_all pid... — waits for every pid; returns 1 if any of them failed.
perf_wait_all() {
  local pid rc=0
  for pid in "$@"; do wait "$pid" || rc=1; done
  return "$rc"
}

perf_purge_cache() {
  # Host page cache must be cold for read tests; `purge` needs root, so this asks for a password.
  if [[ -n "${NTFSMAC_PERF_PURGE_CMD-}" ]]; then
    eval "$NTFSMAC_PERF_PURGE_CMD"
  else
    sudo /usr/sbin/purge
  fi
}

# perf_workdir mountpoint — makes <mountpoint>/ntfsmac-bench/run-<uuid>/ and sets PERF_WORK. The
# one ntfsmac-bench/ folder holds every run, so a drive with data on it is never written elsewhere.
# A symlinked ntfsmac-bench is refused. perf_workdir_cleanup removes the run folder, and
# ntfsmac-bench/ only when this run created it and it is empty.
perf_workdir() {
  PERF_BENCH_DIR="$1/ntfsmac-bench"
  PERF_BENCH_CREATED=0
  PERF_WORK=""
  if [[ -L "$PERF_BENCH_DIR" ]]; then
    printf 'perf-measure: %s is a symlink; refusing to write through it\n' "ntfsmac-bench" >&2
    return 1
  fi
  if [[ ! -d "$PERF_BENCH_DIR" ]]; then
    mkdir "$PERF_BENCH_DIR" || return 1
    PERF_BENCH_CREATED=1
  fi
  PERF_WORK="$PERF_BENCH_DIR/run-$(/usr/bin/uuidgen)"
  mkdir "$PERF_WORK" || { perf_workdir_cleanup; return 1; }
}

perf_workdir_cleanup() {
  [[ -n "${PERF_WORK:-}" ]] && rm -rf "$PERF_WORK"
  if (( ${PERF_BENCH_CREATED:-0} )); then rmdir "$PERF_BENCH_DIR" 2>/dev/null || true; fi
}

# perf_run_throughput mountpoint — prints "metric value" lines (MiB/s, files/s, ms).
perf_run_throughput() {
  local mount_point="$1"
  local seq_mib="${NTFSMAC_PERF_SEQ_MIB:-2048}" small_count="${NTFSMAC_PERF_SMALL_COUNT:-5000}"
  local work src t0 t1 bytes
  perf_workdir "$mount_point" || return 1
  work="$PERF_WORK"
  src="$(mktemp -d "${TMPDIR:-/tmp}/ntfsmac-perf-src.XXXXXX")"
  # shellcheck disable=SC2064 # expand now: the paths are fixed for this run
  trap "rm -rf '$src'; perf_workdir_cleanup" EXIT
  bytes=$((seq_mib * 1048576))

  t0="$(perf_now_ms)"
  /bin/dd if=/dev/zero of="$work/seq.bin" bs=1m count="$seq_mib" 2>/dev/null
  /bin/sync
  t1="$(perf_now_ms)"
  printf 'seq_write_mib_s %s\n' "$(perf_mib_per_s "$bytes" $((t1 - t0)))"

  perf_purge_cache
  t0="$(perf_now_ms)"
  /bin/dd if="$work/seq.bin" of=/dev/null bs=1m 2>/dev/null
  t1="$(perf_now_ms)"
  printf 'seq_read_mib_s %s\n' "$(perf_mib_per_s "$bytes" $((t1 - t0)))"
  rm -f "$work/seq.bin"

  # 16 KiB files built once on the local disk so only the copy onto the mount is timed.
  local i
  /bin/dd if=/dev/urandom of="$src/proto" bs=16k count=1 2>/dev/null
  mkdir "$src/files"
  for ((i = 0; i < small_count; i++)); do cp "$src/proto" "$src/files/f$i"; done

  mkdir "$work/small"
  t0="$(perf_now_ms)"
  /usr/bin/tar -C "$src/files" -cf - . | /usr/bin/tar -C "$work/small" -xf -
  /bin/sync
  t1="$(perf_now_ms)"
  printf 'small_write_files_s %s\n' "$(awk -v n="$small_count" -v ms=$((t1 - t0)) 'BEGIN { if (ms <= 0) print "null"; else printf "%.1f\n", n / (ms / 1000) }')"

  perf_purge_cache
  t0="$(perf_now_ms)"
  /usr/bin/tar -C "$work/small" -cf - . > /dev/null
  t1="$(perf_now_ms)"
  printf 'small_read_files_s %s\n' "$(awk -v n="$small_count" -v ms=$((t1 - t0)) 'BEGIN { if (ms <= 0) print "null"; else printf "%.1f\n", n / (ms / 1000) }')"

  t0="$(perf_now_ms)"
  rm -rf "$work/small"
  t1="$(perf_now_ms)"
  printf 'small_delete_ms %s\n' $((t1 - t0))

  rm -rf "$src"
  perf_workdir_cleanup
  trap - EXIT
}

# perf_run_parallel mountpoint n — the same workloads as perf_run_throughput split over n concurrent
# streams. Rates are aggregate: total work divided by the wall time from the first stream's start
# to the last stream's end. Any failed stream fails the run (no rate is printed for that phase).
perf_run_parallel() {
  local mount_point="$1" n="$2"
  local seq_mib="${NTFSMAC_PERF_SEQ_MIB:-2048}" small_count="${NTFSMAC_PERF_SMALL_COUNT:-5000}"
  local work src t0 t1 i share pids=()
  local seq_shares=() small_shares=()
  perf_workdir "$mount_point" || return 1
  work="$PERF_WORK"
  src="$(mktemp -d "${TMPDIR:-/tmp}/ntfsmac-perf-src.XXXXXX")"
  # shellcheck disable=SC2064 # expand now: the paths are fixed for this run
  trap "rm -rf '$src'; perf_workdir_cleanup" EXIT
  # read loops, not mapfile: /bin/bash on macOS is 3.2
  while read -r share; do seq_shares+=("$share"); done < <(perf_split_counts "$seq_mib" "$n")
  while read -r share; do small_shares+=("$share"); done < <(perf_split_counts "$small_count" "$n")
  printf 'par_streams %s\n' "$n"

  t0="$(perf_now_ms)"
  for ((i = 0; i < n; i++)); do
    /bin/dd if=/dev/zero of="$work/seq$i.bin" bs=1m count="${seq_shares[i]}" 2>/dev/null &
    pids+=("$!")
  done
  perf_wait_all "${pids[@]}" || return 1
  /bin/sync
  t1="$(perf_now_ms)"
  printf 'par_seq_write_mib_s %s\n' "$(perf_mib_per_s $((seq_mib * 1048576)) $((t1 - t0)))"

  perf_purge_cache
  pids=()
  t0="$(perf_now_ms)"
  for ((i = 0; i < n; i++)); do
    /bin/dd if="$work/seq$i.bin" of=/dev/null bs=1m 2>/dev/null &
    pids+=("$!")
  done
  perf_wait_all "${pids[@]}" || return 1
  t1="$(perf_now_ms)"
  printf 'par_seq_read_mib_s %s\n' "$(perf_mib_per_s $((seq_mib * 1048576)) $((t1 - t0)))"
  rm -f "$work"/seq*.bin

  # One local source folder per stream, built before the clock starts.
  /bin/dd if=/dev/urandom of="$src/proto" bs=16k count=1 2>/dev/null
  for ((i = 0; i < n; i++)); do
    mkdir "$src/files$i" "$work/small$i"
    for ((share = 0; share < small_shares[i]; share++)); do cp "$src/proto" "$src/files$i/f$share"; done
  done

  pids=()
  t0="$(perf_now_ms)"
  for ((i = 0; i < n; i++)); do
    { /usr/bin/tar -C "$src/files$i" -cf - . | /usr/bin/tar -C "$work/small$i" -xf -; } &
    pids+=("$!")
  done
  perf_wait_all "${pids[@]}" || return 1
  /bin/sync
  t1="$(perf_now_ms)"
  printf 'par_small_write_files_s %s\n' "$(perf_files_per_s "$small_count" $((t1 - t0)))"

  perf_purge_cache
  pids=()
  t0="$(perf_now_ms)"
  for ((i = 0; i < n; i++)); do
    /usr/bin/tar -C "$work/small$i" -cf - . > /dev/null &
    pids+=("$!")
  done
  perf_wait_all "${pids[@]}" || return 1
  t1="$(perf_now_ms)"
  printf 'par_small_read_files_s %s\n' "$(perf_files_per_s "$small_count" $((t1 - t0)))"

  rm -rf "$src"
  perf_workdir_cleanup
  trap - EXIT
}

# perf_remount disk — prints "unmount_ms N" and "mount_ms N"; returns 1 if either step fails.
perf_remount() {
  local disk="$1" ntfsmac_bin="${NTFSMAC_PERF_NTFSMAC_BIN:-ntfsmac}" t0 t1
  t0="$(perf_now_ms)"
  "$ntfsmac_bin" unmount "$disk" >/dev/null || return 1
  t1="$(perf_now_ms)"
  printf 'unmount_ms %s\n' $((t1 - t0))
  t0="$(perf_now_ms)"
  "$ntfsmac_bin" mount "$disk" >/dev/null || return 1
  t1="$(perf_now_ms)"
  printf 'mount_ms %s\n' $((t1 - t0))
}

# perf_rootfs_kib — size of the active versioned Alpine rootfs cache (preserved copies excluded).
perf_rootfs_kib() {
  local dir="${NTFSMAC_PERF_ANYLINUXFS_HOME:-$HOME/.anylinuxfs}" total=0 d kib
  for d in "$dir"/alpine-*; do
    [[ -d "$d" && "$d" != *.preserved-* ]] || continue
    kib="$(/usr/bin/du -sk "$d" 2>/dev/null | awk '{ print $1 }')" || true
    [[ "$kib" =~ ^[0-9]+$ ]] && total=$((total + kib))
  done
  (( total > 0 )) && printf '%s\n' "$total"
  return 0
}

# perf_drive_model disk — "Device / Media Name" of the parent whole disk (no serial number).
perf_drive_model() {
  local whole="${1%%s[0-9]*}"
  [[ "$1" =~ ^disk[0-9]+s[0-9]+$ ]] || whole="$1"
  /usr/sbin/diskutil info "$whole" 2>/dev/null \
    | awk -F': *' '/Device \/ Media Name:/ { print $2; exit }' || true
}

# perf_metrics_json — "metric value" lines on stdin → JSON object of numbers.
perf_metrics_json() {
  local key value first=1
  printf '{'
  while read -r key value; do
    [[ "$key" =~ ^[a-z_]+$ ]] || continue
    (( first )) || printf ','
    first=0
    printf '"%s":%s' "$key" "$(perf_json_number "$value")"
  done
  printf '}'
}

perf_summary() {
  local aggregate="$1" metrics="$2"
  printf '\n%-28s %12s %12s %9s %5s\n' "process" "max RSS MiB" "mean RSS MiB" "mean CPU%" "pids"
  awk '{ printf "%-28s %12.1f %12.1f %9.1f %5d\n", $1, $2 / 1024, $3 / 1024, $4, $5 }' <<< "$aggregate"
  if [[ -n "$metrics" ]]; then
    printf '\n%-28s %12s\n' "metric" "value"
    awk '{ printf "%-28s %12s\n", $1, $2 }' <<< "$metrics"
  fi
}

perf_main() {
  local disk="" scenario="" duration=120 interval=1 throughput=0 remount=0 parallel=0 out=""
  local repo_root
  repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." &>/dev/null && pwd)"
  out="$repo_root/next_ver/perf/runs.jsonl"

  while (( $# )); do
    case "$1" in
      --disk) disk="${2-}"; shift 2 || perf_die "--disk needs a value" ;;
      --scenario) scenario="${2-}"; shift 2 || perf_die "--scenario needs a value" ;;
      --duration) duration="${2-}"; shift 2 || perf_die "--duration needs a value" ;;
      --interval) interval="${2-}"; shift 2 || perf_die "--interval needs a value" ;;
      --out) out="${2-}"; shift 2 || perf_die "--out needs a value" ;;
      --throughput) throughput=1; shift ;;
      --parallel) parallel="${2-}"; shift 2 || perf_die "--parallel needs a value"
        perf_validate_parallel "$parallel" ;;
      --remount) remount=1; shift ;;
      -h|--help) perf_usage; exit 0 ;;
      *) perf_usage >&2; perf_die "unknown argument: $1" ;;
    esac
  done
  [[ -n "$disk" && -n "$scenario" ]] || { perf_usage >&2; perf_die "--disk and --scenario are required"; }
  perf_validate_args "$disk" "$scenario" "$duration" "$interval"
  perf_validate_workload
  [[ "${NTFSMAC_PERF_PLATFORM_OVERRIDE-$(uname -s)}" == "Darwin" ]] || perf_die "macOS is required"
  [[ "$(id -u)" -ne 0 ]] || perf_die "run as your user, not root (sudo is asked for only where needed)"

  local mount_point
  mount_point="$(perf_find_mountpoint "$disk")" || perf_die "$disk is not mounted by ntfsmac over NFS"
  if (( throughput || parallel )); then
    local free_kib
    free_kib="$(perf_free_kib "$mount_point")"
    (( free_kib >= PERF_MIN_FREE_KIB )) || perf_die "need at least 3 GiB free on the volume for --throughput/--parallel"
  fi

  # shellcheck source=../../cli/lib/version.sh
  source "$repo_root/cli/lib/version.sh"
  ntfsmac_load_product_version "$repo_root"

  printf 'perf-measure: sampling %s for %ss (scenario %s)\n' "$disk" "$duration" "$scenario" >&2
  local samples="" i snapshot started_at anylinuxfs_pid
  started_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  for ((i = 0; i < duration; i += interval)); do
    snapshot="$(perf_ps_snapshot)"
    [[ -n "$snapshot" ]] && samples+="$(awk -v s="$i" '{ print s, $0 }' <<< "$snapshot")"$'\n'
    sleep "$interval"
  done
  local aggregate
  aggregate="$(printf '%s' "$samples" | perf_aggregate)"

  local metrics=""
  anylinuxfs_pid="$(/usr/bin/pgrep -x anylinuxfs 2>/dev/null | head -n 1 || true)"
  local fp
  fp="$(perf_footprint_kib "$anylinuxfs_pid")"
  [[ -n "$fp" ]] && metrics+="footprint_idle_kib $fp"$'\n'
  if (( throughput )); then
    metrics+="$(perf_run_throughput "$mount_point")"$'\n'
    fp="$(perf_footprint_kib "$anylinuxfs_pid")"
    [[ -n "$fp" ]] && metrics+="footprint_after_io_kib $fp"$'\n'
  fi
  if (( parallel )); then
    local par
    par="$(perf_run_parallel "$mount_point" "$parallel")" || perf_die "a parallel stream failed" 1
    metrics+="$par"$'\n'
    fp="$(perf_footprint_kib "$anylinuxfs_pid")"
    [[ -n "$fp" ]] && metrics+="footprint_after_par_kib $fp"$'\n'
  fi
  if (( remount )); then
    metrics+="$(perf_remount "$disk")"$'\n' || perf_die "remount failed" 1
  fi
  local rootfs
  rootfs="$(perf_rootfs_kib)"
  [[ -n "$rootfs" ]] && metrics+="rootfs_kib $rootfs"$'\n'
  metrics="$(printf '%s' "$metrics" | sed '/^$/d')"

  local line
  line="$(printf '{"schema":%s,"scenario":%s,"disk":%s,"started_at":%s,"duration_s":%s,' \
    "$PERF_SCHEMA" "$(perf_json_string "$scenario")" "$(perf_json_string "$disk")" \
    "$(perf_json_string "$started_at")" "$duration")"
  line+="$(printf '"env":{"macos":%s,"chip":%s,"ntfsmac":%s,"vcpus":%s,"ram_mib":%s,"drive_model":%s},' \
    "$(perf_json_string "$(sw_vers -productVersion 2>/dev/null || true)")" \
    "$(perf_json_string "$(sysctl -n machdep.cpu.brand_string 2>/dev/null || true)")" \
    "$(perf_json_string "$NTFSMAC_VERSION ($NTFSMAC_BUILD_VERSION)")" \
    "$(perf_json_number "$(perf_krun_setting num_vcpus)")" \
    "$(perf_json_number "$(perf_krun_setting ram_size_mib)")" \
    "$(perf_json_string "$(perf_drive_model "$disk")")")"
  line+="\"workload\":$(perf_workload_json "$throughput" "$parallel"),"
  line+="\"processes\":$(perf_processes_json <<< "$aggregate"),"
  line+="\"metrics\":$(perf_metrics_json <<< "$metrics"),"
  line+='"guest_mem":null}'

  mkdir -p "$(dirname -- "$out")"
  printf '%s\n' "$line" >> "$out"
  perf_summary "$aggregate" "$metrics"
  printf '\nperf-measure: appended 1 run to %s\n' "$out" >&2
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  perf_main "$@"
fi
