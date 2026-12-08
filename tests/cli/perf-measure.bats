#!/usr/bin/env bats
# Pure parts of the live performance harness (T14): argument validation, ntfsmac-mount detection,
# process sampling/aggregation, JSON output. External binaries are fakes; nothing real is measured.

setup() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  SCRIPT="$REPO_ROOT/tests/live/perf-measure.sh"
  STUB_DIR="$(mktemp -d "${BATS_TMPDIR:-${TMPDIR:-/tmp}}/perf-measure.XXXXXX")"
  export NTFSMAC_PERF_MOUNT_OUTPUT="disk4s2.local:/mnt/disk4s2 on /Volumes/My Drive (nfs, nodev, nosuid, mounted by me)"
  export NTFSMAC_PERF_PLATFORM_OVERRIDE="Darwin"
  export NTFSMAC_PERF_DF_OUTPUT=$'Filesystem 1024-blocks Used Available Capacity Mounted on\ndisk4s2.local:/mnt/disk4s2 100000000 1000 99999000 1% /Volumes/My Drive'
  export NTFSMAC_PERF_ANYLINUXFS_HOME="$STUB_DIR/anylinuxfs-home"
  export NTFSMAC_PERF_ANYLINUXFS_CONFIG="$STUB_DIR/anylinuxfs-home/config.toml"
  export NTFSMAC_PERF_FOOTPRINT_BIN="$STUB_DIR/no-footprint"

  cat > "$STUB_DIR/ps" <<'STUB'
#!/bin/bash
cat <<'OUT'
  101  51200   3.0 /usr/local/ntfsmac/bin/anylinuxfs
  102   4096   0.5 /usr/local/ntfsmac/libexec/vmnet-helper
  103  81920   1.0 /Applications/ntfsmac.app/Contents/MacOS/ntfsmac-gui
  104   2048   0.0 /Library/PrivilegedHelperTools/com.khr898.ntfsmac.helper
  105  99999  50.0 /Applications/Some App.app/Contents/MacOS/Some App
  106   1000   0.0 /usr/bin/anylinuxfs-lookalike
OUT
STUB
  chmod +x "$STUB_DIR/ps"
  export NTFSMAC_PERF_PS_BIN="$STUB_DIR/ps"
}

teardown() {
  rm -rf "$STUB_DIR"
}

load_functions() {
  # shellcheck source=../live/perf-measure.sh
  source "$SCRIPT"
}

assert_valid_json() {
  printf '%s' "$1" | /usr/bin/jq -e . >/dev/null
}

@test "perf-measure: rejects a device name that fails the ntfsmac regex" {
  run bash "$SCRIPT" --disk "disk4s2; rm -rf /" --scenario a
  [ "$status" -eq 2 ]
  [[ "$output" == *"invalid --disk"* ]] || false
}

@test "perf-measure: rejects a scenario with path characters" {
  run bash "$SCRIPT" --disk disk4s2 --scenario "../x"
  [ "$status" -eq 2 ]
  [[ "$output" == *"invalid --scenario"* ]] || false
}

@test "perf-measure: rejects durations outside 1-3600" {
  run bash "$SCRIPT" --disk disk4s2 --scenario a --duration 0
  [ "$status" -eq 2 ]
  run bash "$SCRIPT" --disk disk4s2 --scenario a --duration 3601
  [ "$status" -eq 2 ]
  run bash "$SCRIPT" --disk disk4s2 --scenario a --duration 1x
  [ "$status" -eq 2 ]
}

@test "perf-measure: requires --disk and --scenario" {
  run bash "$SCRIPT" --scenario a
  [ "$status" -eq 2 ]
  [[ "$output" == *"required"* ]] || false
}

@test "perf-measure: refuses a device that is not an ntfsmac NFS mount" {
  run bash "$SCRIPT" --disk disk9s1 --scenario a --duration 1
  [ "$status" -eq 2 ]
  [[ "$output" == *"not mounted by ntfsmac"* ]] || false
}

@test "perf-measure: mount detection ignores look-alike hosts and non-NFS lines" {
  load_functions
  NTFSMAC_PERF_MOUNT_OUTPUT=$'disk40s2.local:/mnt/x on /Volumes/A (nfs)\nevil.disk4s2.local:/x on /Volumes/B (nfs)\ndisk4s2.local:/x on /Volumes/C (smbfs)'
  run perf_find_mountpoint disk4s2
  [ "$status" -eq 1 ]
}

@test "perf-measure: mount detection returns a mount point with spaces and accepts -N hosts" {
  load_functions
  run perf_find_mountpoint disk4s2
  [ "$status" -eq 0 ]
  [ "$output" = "/Volumes/My Drive" ]
  NTFSMAC_PERF_MOUNT_OUTPUT="disk4s2-1.local:/mnt/disk4s2 on /Volumes/X (nfs)"
  run perf_find_mountpoint disk4s2
  [ "$output" = "/Volumes/X" ]
}

@test "perf-measure: --throughput refuses a volume with under 3 GiB free" {
  export NTFSMAC_PERF_DF_OUTPUT=$'Filesystem 1024-blocks Used Available Capacity Mounted on\nx 100 1 3145727 1% /Volumes/My Drive'
  run bash "$SCRIPT" --disk disk4s2 --scenario a --duration 1 --throughput --out "$STUB_DIR/runs.jsonl"
  [ "$status" -eq 2 ]
  [[ "$output" == *"3 GiB free"* ]] || false
  [ ! -e "$STUB_DIR/runs.jsonl" ]
}

@test "perf-measure: process snapshot keeps only ntfsmac executables by exact basename" {
  load_functions
  run perf_ps_snapshot
  [ "$status" -eq 0 ]
  [ "${#lines[@]}" -eq 4 ]
  [[ "$output" == *"101 51200 3.0 anylinuxfs"* ]] || false
  [[ "$output" == *"104 2048 0.0 com.khr898.ntfsmac.helper"* ]] || false
  [[ "$output" != *"Some App"* ]] || false
  [[ "$output" != *"lookalike"* ]] || false
}

@test "perf-measure: aggregation sums same-named processes per sample and counts distinct pids" {
  load_functions
  run perf_aggregate <<'IN'
0 101 1000 2.0 anylinuxfs
0 201 3000 4.0 anylinuxfs
1 101 2000 0.0 anylinuxfs
2 301 500 1.0 vmnet-helper
IN
  [ "$status" -eq 0 ]
  # anylinuxfs: sample0 = 4000 KiB / 6.0%, sample1 = 2000 / 0.0 → max 4000, mean 3000, cpu 3.0, 2 pids
  [ "${lines[0]}" = "anylinuxfs 4000 3000 3.0 2" ]
  [ "${lines[1]}" = "vmnet-helper 500 500 1.0 1" ]
}

@test "perf-measure: JSON strings escape quotes, backslashes and control characters" {
  load_functions
  run perf_json_string $'a"b\\c\nd\001e'
  [ "$output" = '"a\"b\\c\nde"' ]
  run perf_json_number "12.5"
  [ "$output" = "12.5" ]
  run perf_json_number "n/a"
  [ "$output" = "null" ]
}

@test "perf-measure: footprint output is converted to KiB" {
  load_functions
  run perf_parse_footprint <<< "anylinuxfs [101]: 64-bit    Footprint: 12 MB (16384 bytes per page)"
  [ "$output" = "12288" ]
  run perf_parse_footprint <<< "x [1]: 64-bit Footprint: 1.5 GB"
  [ "$output" = "1572864" ]
}

@test "perf-measure: krun settings are read only from the [krun] table" {
  load_functions
  mkdir -p "$NTFSMAC_PERF_ANYLINUXFS_HOME"
  cat > "$NTFSMAC_PERF_ANYLINUXFS_CONFIG" <<'TOML'
[network]
num_vcpus = 9
[krun]
num_vcpus = 2 # comment
ram_size_mib = 768
TOML
  run perf_krun_setting num_vcpus
  [ "$output" = "2" ]
  run perf_krun_setting ram_size_mib
  [ "$output" = "768" ]
}

@test "perf-measure: end-to-end idle run appends one valid JSON line without the mount path" {
  run bash "$SCRIPT" --disk disk4s2 --scenario b_gui_hidden --duration 1 --out "$STUB_DIR/runs.jsonl"
  [ "$status" -eq 0 ]
  [ "$(wc -l < "$STUB_DIR/runs.jsonl" | tr -d ' ')" -eq 1 ]
  line="$(cat "$STUB_DIR/runs.jsonl")"
  assert_valid_json "$line"
  [[ "$line" == *'"scenario":"b_gui_hidden"'* ]] || false
  [[ "$line" == *'"anylinuxfs":{"max_rss_kib":51200'* ]] || false
  [[ "$line" != *"My Drive"* ]] || false
  [[ "$line" != *"/Volumes"* ]] || false
  [[ "$output" == *"anylinuxfs"* ]] || false
}

@test "perf-measure: --remount times unmount then mount through ntfsmac" {
  cat > "$STUB_DIR/ntfsmac" <<STUB
#!/bin/bash
echo "\$*" >> "$STUB_DIR/ntfsmac.calls"
STUB
  chmod +x "$STUB_DIR/ntfsmac"
  export NTFSMAC_PERF_NTFSMAC_BIN="$STUB_DIR/ntfsmac"
  run bash "$SCRIPT" --disk disk4s2 --scenario remount --duration 1 --remount --out "$STUB_DIR/runs.jsonl"
  [ "$status" -eq 0 ]
  [ "$(cat "$STUB_DIR/ntfsmac.calls")" = $'unmount disk4s2\nmount disk4s2' ]
  line="$(cat "$STUB_DIR/runs.jsonl")"
  assert_valid_json "$line"
  [[ "$line" == *'"unmount_ms":'* ]] || false
  [[ "$line" == *'"mount_ms":'* ]] || false
}

@test "perf-measure: throughput workloads stay inside a temp folder and clean it up" {
  load_functions
  vol="$STUB_DIR/volume"
  mkdir -p "$vol"
  : > "$vol/user-file"
  export NTFSMAC_PERF_SEQ_MIB=1 NTFSMAC_PERF_SMALL_COUNT=5 NTFSMAC_PERF_PURGE_CMD=true
  run perf_run_throughput "$vol"
  [ "$status" -eq 0 ]
  [[ "$output" == *"seq_write_mib_s "* ]] || false
  [[ "$output" == *"seq_read_mib_s "* ]] || false
  [[ "$output" == *"small_write_files_s "* ]] || false
  [[ "$output" == *"small_read_files_s "* ]] || false
  [[ "$output" == *"small_delete_ms "* ]] || false
  [ "$(ls -A "$vol")" = "user-file" ]
}

@test "perf-measure: --parallel accepts 1-16 streams only" {
  run bash "$SCRIPT" --disk disk4s2 --scenario a --parallel 0
  [ "$status" -eq 2 ]
  [[ "$output" == *"invalid --parallel"* ]] || false
  run bash "$SCRIPT" --disk disk4s2 --scenario a --parallel 17
  [ "$status" -eq 2 ]
  run bash "$SCRIPT" --disk disk4s2 --scenario a --parallel "4; true"
  [ "$status" -eq 2 ]
  run bash "$SCRIPT" --disk disk4s2 --scenario a --parallel
  [ "$status" -eq 2 ]
}

@test "perf-measure: --parallel refuses a volume with under 3 GiB free" {
  export NTFSMAC_PERF_DF_OUTPUT=$'Filesystem 1024-blocks Used Available Capacity Mounted on\nx 100 99 1 99% /Volumes/x'
  run bash "$SCRIPT" --disk disk4s2 --scenario a --parallel 4
  [ "$status" -eq 2 ]
  [[ "$output" == *"3 GiB free"* ]] || false
}

@test "perf-measure: work is split across streams with the remainder on the first ones" {
  load_functions
  [ "$(perf_split_counts 5000 4 | tr '\n' ' ')" = "1250 1250 1250 1250 " ]
  [ "$(perf_split_counts 2048 3 | tr '\n' ' ')" = "683 683 682 " ]
  [ "$(perf_split_counts 10 1 | tr '\n' ' ')" = "10 " ]
  [ "$(perf_split_counts 5000 3 | awk '{ s += $1 } END { print s }')" = "5000" ]
}

@test "perf-measure: aggregate rates are total work over the wall time of all streams" {
  load_functions
  # 4 streams x 512 MiB finishing together after 2 s = 1024 MiB/s aggregate
  [ "$(perf_mib_per_s $((2048 * 1048576)) 2000)" = "1024.0" ]
  [ "$(perf_files_per_s 5000 2500)" = "2000.0" ]
  [ "$(perf_files_per_s 5000 0)" = "null" ]
}

@test "perf-measure: parallel workloads report aggregate metrics, stay in a temp folder and clean up" {
  load_functions
  vol="$STUB_DIR/volume"
  mkdir -p "$vol"
  : > "$vol/user-file"
  export NTFSMAC_PERF_SEQ_MIB=4 NTFSMAC_PERF_SMALL_COUNT=10 NTFSMAC_PERF_PURGE_CMD=true
  run perf_run_parallel "$vol" 3
  [ "$status" -eq 0 ]
  [[ "$output" == *"par_streams 3"* ]] || false
  [[ "$output" == *"par_seq_write_mib_s "* ]] || false
  [[ "$output" == *"par_seq_read_mib_s "* ]] || false
  [[ "$output" == *"par_small_write_files_s "* ]] || false
  [[ "$output" == *"par_small_read_files_s "* ]] || false
  [ "$(ls -A "$vol")" = "user-file" ]
}

@test "perf-measure: a failed parallel stream fails the run instead of reporting a rate" {
  load_functions
  vol="$STUB_DIR/volume"
  mkdir -p "$vol"
  export NTFSMAC_PERF_SEQ_MIB=2 NTFSMAC_PERF_SMALL_COUNT=4 NTFSMAC_PERF_PURGE_CMD=true
  chmod 0500 "$vol"
  run perf_run_parallel "$vol" 2
  chmod 0700 "$vol"
  [ "$status" -ne 0 ]
  [[ "$output" != *"par_seq_write_mib_s "* ]] || false
}

@test "perf-measure: an idle run records no workload" {
  run bash "$SCRIPT" --disk disk4s2 --scenario idle --duration 1 --out "$STUB_DIR/runs.jsonl"
  [ "$status" -eq 0 ]
  line="$(cat "$STUB_DIR/runs.jsonl")"
  assert_valid_json "$line"
  [[ "$line" == *'"workload":null'* ]] || false
}

@test "perf-measure: throughput runs record the workload size, defaults and overrides" {
  load_functions
  unset NTFSMAC_PERF_SEQ_MIB NTFSMAC_PERF_SMALL_COUNT
  [ "$(perf_workload_json 1 0)" = '{"seq_mib":2048,"small_count":5000,"parallel":null}' ]
  export NTFSMAC_PERF_SEQ_MIB=512 NTFSMAC_PERF_SMALL_COUNT=1000
  [ "$(perf_workload_json 1 4)" = '{"seq_mib":512,"small_count":1000,"parallel":4}' ]
  [ "$(perf_workload_json 0 0)" = 'null' ]
}

@test "perf-measure: rejects workload size overrides that are not positive integers" {
  NTFSMAC_PERF_SEQ_MIB=0 run bash "$SCRIPT" --disk disk4s2 --scenario t --duration 1 --throughput --out "$STUB_DIR/runs.jsonl"
  [ "$status" -eq 2 ]
  [[ "$output" == *"NTFSMAC_PERF_SEQ_MIB"* ]] || false
  NTFSMAC_PERF_SMALL_COUNT='5;rm' run bash "$SCRIPT" --disk disk4s2 --scenario t --duration 1 --throughput --out "$STUB_DIR/runs.jsonl"
  [ "$status" -eq 2 ]
  [[ "$output" == *"NTFSMAC_PERF_SMALL_COUNT"* ]] || false
  [ ! -e "$STUB_DIR/runs.jsonl" ]
}

@test "perf-measure: workloads write only inside an existing ntfsmac-bench folder and keep it" {
  load_functions
  vol="$STUB_DIR/volume"
  mkdir -p "$vol/ntfsmac-bench"
  : > "$vol/user-file"
  chmod 555 "$vol"
  export NTFSMAC_PERF_SEQ_MIB=1 NTFSMAC_PERF_SMALL_COUNT=5 NTFSMAC_PERF_PURGE_CMD=true
  run perf_run_throughput "$vol"
  status_tp="$status"
  run perf_run_parallel "$vol" 2
  status_par="$status"
  chmod 755 "$vol"
  [ "$status_tp" -eq 0 ]
  [ "$status_par" -eq 0 ]
  [ -d "$vol/ntfsmac-bench" ]
  [ -z "$(ls -A "$vol/ntfsmac-bench")" ]
}
