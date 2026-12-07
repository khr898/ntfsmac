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

@test "throughput-matrix: every knob K1-K9 has a variant, risky ones are labelled, K10 is not a variant" {
  load_functions
  run matrix_variants
  [ "$status" -eq 0 ]
  for k in K1 K2 K3 K4 K5 K6 K7 K8 K9; do
    [[ "$output" == *$'\t'"$k"$'\t'* ]] || false
  done
  [[ "$output" != *"K10"* ]] || false
  [ "$(awk -F'\t' '$2 == "K6" { print $3 }' <<< "$output")" = "risky" ]
  [ "$(awk -F'\t' '$2 == "K7" { print $3 }' <<< "$output")" = "risky" ]
  # every row has exactly 9 fields
  [ -z "$(awk -F'\t' 'NF != 9' <<< "$output")" ]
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
