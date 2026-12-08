#!/usr/bin/env bats
# Pure parts of the T18 throughput matrix: variant table, argv builder (soft always kept), median,
# and the refusals that keep it off real data and out of unprivileged runs.

setup() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  SCRIPT="$REPO_ROOT/tests/live/throughput-matrix.sh"
}

load_functions() {
  # shellcheck source=../live/throughput-matrix.sh
  source "$SCRIPT"
}

@test "throughput-matrix: refuses to run without --disposable" {
  NTFSMAC_BENCH_EUID=0 SUDO_USER=someone run bash "$SCRIPT" --disk disk4s2
  [ "$status" -eq 2 ]
  [[ "$output" == *"--disposable"* ]] || false
}

@test "throughput-matrix: refuses to run unprivileged" {
  NTFSMAC_BENCH_EUID=501 run bash "$SCRIPT" --disk disk4s2 --disposable
  [ "$status" -eq 2 ]
  [[ "$output" == *"sudo"* ]] || false
}

@test "throughput-matrix: refuses a root shell with no invoking user" {
  NTFSMAC_BENCH_EUID=0 SUDO_USER=root run bash "$SCRIPT" --disk disk4s2 --disposable
  [ "$status" -eq 2 ]
  [[ "$output" == *"SUDO_USER"* ]] || false
}

@test "throughput-matrix: validates disk, runs and knobs" {
  run bash "$SCRIPT" --disk "/dev/disk4s2" --disposable
  [ "$status" -eq 2 ]
  run bash "$SCRIPT" --disk disk4s2 --disposable --runs 0
  [ "$status" -eq 2 ]
  run bash "$SCRIPT" --disk disk4s2 --disposable --knobs "K1;rm"
  [ "$status" -eq 2 ]
}

@test "throughput-matrix: every knob K1-K10 has a variant and risky ones are labelled" {
  load_functions
  run matrix_variants
  [ "$status" -eq 0 ]
  for k in K1 K2 K3 K4 K5 K6 K7 K8 K9 K10; do
    [[ "$output" == *$'\t'"$k"$'\t'* ]] || false
  done
  [ "$(awk -F'\t' '$2 == "K6" { print $3 }' <<< "$output")" = "risky" ]
  [ "$(awk -F'\t' '$2 == "K7" { print $3 }' <<< "$output")" = "risky" ]
  # every row has exactly 10 fields
  [ -z "$(awk -F'\t' 'NF != 10' <<< "$output")" ]
}

@test "throughput-matrix: K1 ladders vCPUs 1, 2, 4, 6, 8 and K10 ladders nfsd threads 1-16 as safe variants" {
  load_functions
  run matrix_variants
  [ "$(awk -F'\t' '$2 == "K1" { printf "%s ", $4 }' <<< "$output")" = "1 2 4 6 8 " ]
  [ "$(awk -F'\t' '$2 == "K10" { printf "%s ", $10 }' <<< "$output")" = "1 2 4 8 16 " ]
  [ -z "$(awk -F'\t' '($2 == "K1" || $2 == "K10") && $3 != "safe"' <<< "$output")" ]
  # K10 keeps the vCPU count fixed (filled in at run time) and sets nothing else
  [ -z "$(awk -F'\t' '$2 == "K10" && ($4 != "-" || $5 != "-" || $6 != "-" || $7 != "-" || $8 != "-" || $9 != "-")' <<< "$output")" ]
  # only K10 sets threads
  [ -z "$(awk -F'\t' '$2 != "K10" && $10 != "-"' <<< "$output")" ]
}

@test "throughput-matrix: vCPU variants above the host's performance-core count are dropped" {
  load_functions
  run bash -c 'source "$1"; matrix_variants | matrix_cap_vcpus 5' _ "$SCRIPT"
  [ "$(awk -F'\t' '$2 == "K1" { printf "%s ", $4 }' <<< "$output")" = "1 2 4 " ]
  # non-K1 rows are untouched
  [ "$(wc -l <<< "$output" | tr -d ' ')" -eq $(( $(matrix_variants | wc -l) - 2 )) ]
}

@test "throughput-matrix: the performance-core count comes from hw.perflevel0 and is a positive number" {
  load_functions
  NTFSMAC_BENCH_PCORES=6 run matrix_host_pcores
  [ "$output" = "6" ]
  NTFSMAC_BENCH_PCORES="x" run matrix_host_pcores
  [ "$status" -ne 0 ]
}

@test "throughput-matrix: thread count is passed to the guest only as a validated env var" {
  load_functions
  run matrix_thread_env 8
  [ "$output" = "NTFSMAC_NFSD_THREADS=8" ]
  run matrix_thread_env -
  [ -z "$output" ]
  run matrix_thread_env "8;rm"
  [ "$status" -ne 0 ]
  run matrix_thread_env 100
  [ "$status" -ne 0 ]
}

@test "throughput-matrix: --parallel and --k10-vcpus are validated" {
  NTFSMAC_BENCH_EUID=0 SUDO_USER=someone run bash "$SCRIPT" --disk disk4s2 --disposable --parallel 0
  [ "$status" -eq 2 ]
  NTFSMAC_BENCH_EUID=0 SUDO_USER=someone run bash "$SCRIPT" --disk disk4s2 --disposable --parallel 17
  [ "$status" -eq 2 ]
  NTFSMAC_BENCH_EUID=0 SUDO_USER=someone run bash "$SCRIPT" --disk disk4s2 --disposable --k10-vcpus 0
  [ "$status" -eq 2 ]
  NTFSMAC_BENCH_EUID=0 SUDO_USER=someone run bash "$SCRIPT" --disk disk4s2 --disposable --k10-vcpus "2;x"
  [ "$status" -eq 2 ]
}

@test "throughput-matrix: ladder keeps climbing while a step gains >= 10% on any metric" {
  load_functions
  # value seq_w par_seq_w small_w par_small_w
  run matrix_ladder_pick <<< $'1 100 100 50 50\n2 105 130 50 50\n4 108 140 52 52'
  # 1->2 gains 30% on par_seq_w; 2->4 gains < 10% everywhere -> keep 2
  [ "$output" = "2" ]
}

@test "throughput-matrix: ladder stays at the smallest value when the first step gains < 10%" {
  load_functions
  run matrix_ladder_pick <<< $'1 100 100 50 50\n2 109 105 54 53\n4 300 300 300 300'
  [ "$output" = "1" ]
}

@test "throughput-matrix: ladder takes the largest value when every step gains" {
  load_functions
  run matrix_ladder_pick <<< $'1 100 100 50 50\n2 100 100 60 50\n4 100 100 70 50'
  [ "$output" = "4" ]
}

@test "throughput-matrix: ladder ignores null medians and a value with no data" {
  load_functions
  run matrix_ladder_pick <<< $'1 100 null 50 50\n2 null null null null\n4 200 200 100 100'
  [ "$output" = "1" ]
}

@test "throughput-matrix: --knobs selects those variants plus the baseline" {
  load_functions
  run matrix_select_variants "K6"
  [ "${#lines[@]}" -eq 2 ]
  [[ "${lines[0]}" == base$'\t'* ]] || false
  [[ "${lines[1]}" == async$'\t'* ]] || false
}

@test "throughput-matrix: NFS option overrides replace keys in place and keep soft" {
  load_functions
  run matrix_merge_nfs_opts "soft,nosuid,nodev,rsize=1048576,wsize=1048576,readahead=16" "readahead=64"
  [ "$output" = "soft,nosuid,nodev,rsize=1048576,wsize=1048576,readahead=64" ]
  run matrix_merge_nfs_opts "soft,nosuid" "actimeo=10"
  [ "$output" = "soft,nosuid,actimeo=10" ]
}

@test "throughput-matrix: an override can never drop soft or add hard" {
  load_functions
  run matrix_merge_nfs_opts "nosuid,nodev" "hard,readahead=32"
  [[ "$output" != *"hard"* ]] || false
  [[ ",$output," == *",soft,"* ]] || false
}

@test "throughput-matrix: direct argv starts from the exact nfs-mount.sh options" {
  load_functions
  run matrix_direct_argv disk4s2 - - - -
  [ "${lines[0]}" = "mount" ]
  [ "${lines[1]}" = "/dev/disk4s2" ]
  [ "${lines[2]}" = "--net-helper" ]
  [ "${lines[3]}" = "vmnet" ]
  [ "${lines[4]}" = "--nfs-options" ]
  [ "${lines[5]}" = "soft,nosuid,nodev,rsize=1048576,wsize=1048576,readahead=16" ]
  [ "${#lines[@]}" -eq 6 ]
  # keep in step with the product argv
  grep -q 'nfs_opts="$nfs_opts,nosuid,nodev,rsize=1048576,wsize=1048576,readahead=16"' "$REPO_ROOT/cli/lib/nfs-mount.sh"
}

@test "throughput-matrix: direct argv adds export, guest and offloading options as separate words" {
  load_functions
  run matrix_direct_argv disk4s2 - "rw,async,no_subtree_check,no_root_squash,insecure" noatime disabled
  [ "${lines[6]}" = "--nfs-export-opts" ]
  [ "${lines[7]}" = "rw,async,no_subtree_check,no_root_squash,insecure" ]
  [ "${lines[8]}" = "-o" ]
  [ "${lines[9]}" = "noatime" ]
  [ "${lines[10]}" = "--vmnet-offloading" ]
  [ "${lines[11]}" = "disabled" ]
}

@test "throughput-matrix: median handles odd, even, null and empty input" {
  load_functions
  run matrix_median <<< $'30\n10\n20'
  [ "$output" = "20.0" ]
  run matrix_median <<< $'10\n20\nnull\n40\n30'
  [ "$output" = "25.0" ]
  run matrix_median <<< ""
  [ "$output" = "null" ]
}

@test "throughput-matrix: possibly-empty arrays are expanded safely for /bin/bash 3.2 under set -u" {
  # bash 3.2 treats "${a[@]}" of an empty array as unbound; the baseline has no extra flags
  run /bin/bash -c 'set -u; a=(); printf "<%s>" ${a[@]+"${a[@]}"} end'
  [ "$output" = "<end>" ]
  ! grep -nE '[^+]"\$\{(extra|thread_env)\[@\]\}"' "$SCRIPT"
  [ "$(grep -c '${extra\[@\]+"${extra\[@\]}"}' "$SCRIPT")" -eq 1 ]
  [ "$(grep -c '${thread_env\[@\]+"${thread_env\[@\]}"}' "$SCRIPT")" -eq 1 ]
}

@test "throughput-matrix: --safe-only replaces --disposable for a drive with data on it" {
  NTFSMAC_BENCH_EUID=501 run bash "$SCRIPT" --disk disk4s2 --safe-only
  [ "$status" -eq 2 ]
  [[ "$output" != *"--disposable"* ]] || false
  [[ "$output" == *"sudo"* ]] || false
}

@test "throughput-matrix: safe-only selection keeps only safe variants" {
  load_functions
  run matrix_select_variants "" 1
  [ "$status" -eq 0 ]
  [[ "${lines[0]}" == base$'\t'* ]] || false
  for line in "${lines[@]}"; do
    [ "$(cut -f3 <<< "$line")" = "safe" ]
  done
  [[ "$output" != *async* && "$output" != *ntfs3* && "$output" != *vers4* && "$output" != *actimeo* ]] || false
  run matrix_select_variants "K6,K7" 1
  [ "${#lines[@]}" -eq 1 ]
  [[ "${lines[0]}" == base$'\t'* ]] || false
}
