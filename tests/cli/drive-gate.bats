#!/usr/bin/env bats
# Pure parts of tests/live/drive-gate.sh (T16 drive gate): argument checks and the guard that keeps
# every write and delete inside the gate's own .ntfsmac-gate-<uuid> folder on the user's volume.

setup() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  SCRIPT="$REPO_ROOT/tests/live/drive-gate.sh"
  WORK="$(mktemp -d "${BATS_TMPDIR:-${TMPDIR:-/tmp}}/drive-gate.XXXXXX")"
}

teardown() {
  chmod -R u+w "$WORK" 2>/dev/null || true
  rm -rf "$WORK"
}

load_functions() {
  # shellcheck source=../live/drive-gate.sh
  source "$SCRIPT"
  # The gate runs `set +e`; turn errexit back on or every [ ] check after this would be ignored.
  set -e
}

@test "drive-gate: rejects a device name that fails the ntfsmac regex" {
  run bash "$SCRIPT" --disk "disk4s2; rm -rf /"
  [ "$status" -eq 2 ]
  [[ "$output" == *"invalid --disk"* ]] || false
}

@test "drive-gate: only ntfs-3g and ntfs3 are accepted as --fs-driver" {
  run bash "$SCRIPT" --disk disk4s2 --fs-driver ext4
  [ "$status" -eq 2 ]
  [[ "$output" == *"invalid --fs-driver"* ]] || false
}

@test "drive-gate: --mode accepts rw, ro and unplug only" {
  run bash "$SCRIPT" --disk disk4s2 --mode wipe
  [ "$status" -eq 2 ]
  [[ "$output" == *"invalid --mode"* ]] || false
}

@test "drive-gate: refuses to run as root (ntfsmac elevates itself per command)" {
  NTFSMAC_GATE_EUID=0 run bash "$SCRIPT" --disk disk4s2
  [ "$status" -eq 2 ]
  [[ "$output" == *"not root"* ]] || false
}

@test "drive-gate: the work folder must be a direct .ntfsmac-gate-<uuid> child of the mount point" {
  load_functions
  run gate_work_dir_ok "/Volumes/My Drive" "/Volumes/My Drive/.ntfsmac-gate-0F1E2D3C-4B5A-6978-8796-A5B4C3D2E1F0"
  [ "$status" -eq 0 ]
  for bad in "/Volumes/My Drive" "/Volumes/My Drive/" "/Volumes/My Drive/Photos" \
              "/Volumes/My Drive/.ntfsmac-gate-" "/Volumes/My Drive/.ntfsmac-gate-x/../Photos" \
              "/Volumes/My Drive/sub/.ntfsmac-gate-0F1E2D3C-4B5A-6978-8796-A5B4C3D2E1F0" \
              "/Volumes/Other/.ntfsmac-gate-0F1E2D3C-4B5A-6978-8796-A5B4C3D2E1F0" ""; do
    run gate_work_dir_ok "/Volumes/My Drive" "$bad"
    [ "$status" -ne 0 ]
  done
}

@test "drive-gate: cleanup removes only the gate folder and refuses anything else" {
  load_functions
  local mp="$WORK/vol"
  mkdir -p "$mp/Photos" "$mp/.ntfsmac-gate-0F1E2D3C-4B5A-6978-8796-A5B4C3D2E1F0"
  : > "$mp/user-file"
  : > "$mp/.ntfsmac-gate-0F1E2D3C-4B5A-6978-8796-A5B4C3D2E1F0/test.bin"
  run gate_remove_work_dir "$mp" "$mp/Photos"
  [ "$status" -ne 0 ]
  [ -d "$mp/Photos" ]
  run gate_remove_work_dir "$mp" "$mp/.ntfsmac-gate-0F1E2D3C-4B5A-6978-8796-A5B4C3D2E1F0"
  [ "$status" -eq 0 ]
  [ "$(ls -A "$mp" | sort | tr '\n' ' ')" = "Photos user-file " ]
}

@test "drive-gate: results print only fixed tokens, never the mount path or volume name" {
  load_functions
  run gate_result PASS "ntfs-3g write + cold read-back hash matches"
  [ "$output" = "PASS  ntfs-3g write + cold read-back hash matches" ]
}

@test "drive-gate: ro mode mounts with --read-only; rw mode does not" {
  local stub="$WORK/ntfsmac"
  printf '#!/bin/bash\necho "$*" >> "%s/calls"\n' "$WORK" > "$stub"
  chmod +x "$stub"
  load_functions
  GATE_NTFSMAC="$stub" GATE_DISK=disk4s2 GATE_DRIVER=ntfs3 GATE_MODE=ro gate_mount
  GATE_NTFSMAC="$stub" GATE_DISK=disk4s2 GATE_DRIVER=ntfs-3g GATE_MODE=rw gate_mount
  [ "$(cat "$WORK/calls")" = $'mount --fs-driver ntfs3 --read-only disk4s2\nmount disk4s2' ]
}

@test "drive-gate: reads at most 5 existing files and skips the gate folder" {
  load_functions
  local mp="$WORK/vol" i
  mkdir -p "$mp/.ntfsmac-gate-0F1E2D3C-4B5A-6978-8796-A5B4C3D2E1F0"
  for i in 1 2 3 4 5 6 7; do printf 'x' > "$mp/f$i"; done
  GATE_DRIVER=ntfs-3g run gate_read_existing "$mp"
  [[ "$output" == "PASS  ntfs-3g reads existing files (5 checked)" ]] || false
}

@test "drive-gate: refuses when two different ntfsmac installs are on PATH and none is chosen" {
  mkdir -p "$WORK/a" "$WORK/b"
  printf '#!/bin/sh\nexit 0\n' > "$WORK/a/ntfsmac"
  printf '#!/bin/sh\nexit 1\n' > "$WORK/b/ntfsmac"
  chmod +x "$WORK/a/ntfsmac" "$WORK/b/ntfsmac"
  NTFSMAC_GATE_EUID=501 PATH="$WORK/a:$WORK/b:/usr/bin:/bin" run bash "$SCRIPT" --disk disk4s2
  [ "$status" -eq 2 ]
  [[ "$output" == *"more than one ntfsmac"* ]] || false
  [[ "$output" == *"NTFSMAC_GATE_NTFSMAC_BIN"* ]] || false
}

@test "drive-gate: after a re-plug, finds the volume again by its partition UUID even if renumbered" {
  load_functions
  diskutil() {
    [[ "$1 $2" == "info -plist" ]] || return 1
    case "$3" in
      /dev/disk10s4|ABCD-1234)
        [[ -e "$WORK/replugged" || "$3" == /dev/disk10s4 ]] || return 1
        local id=disk10s4; [[ -e "$WORK/replugged" ]] && id=disk11s4
        printf '<?xml version="1.0"?><plist version="1.0"><dict><key>DeviceIdentifier</key><string>%s</string><key>DiskUUID</key><string>ABCD-1234</string></dict></plist>' "$id" ;;
      *) return 1 ;;
    esac
  }
  GATE_DISK=disk10s4
  run gate_disk_uuid
  [ "$output" = "ABCD-1234" ]
  run gate_wait_for_volume ABCD-1234 1
  [ "$status" -ne 0 ]
  touch "$WORK/replugged"
  gate_wait_for_volume ABCD-1234 1
  [ "$GATE_DISK" = "disk11s4" ]
}

@test "drive-gate: an MBR partition with no UUID is found again by its size and type" {
  load_functions
  diskutil() {
    if [[ "$1 $2 $3" == "list -plist external" ]]; then
      local id=disk10; [[ -e "$WORK/replugged" ]] && id=disk11
      printf '<?xml version="1.0"?><plist version="1.0"><dict><key>AllDisks</key><array><string>disk4</string><string>disk4s1</string><string>%s</string><string>%ss1</string></array></dict></plist>' "$id" "$id"
      return 0
    fi
    [[ "$1 $2" == "info -plist" ]] || return 1
    case "$3" in
      /dev/disk10s1|/dev/disk11s1) printf '<?xml version="1.0"?><plist version="1.0"><dict><key>DeviceIdentifier</key><string>%s</string><key>TotalSize</key><integer>16121856000</integer><key>Content</key><string>Windows_NTFS</string></dict></plist>' "${3#/dev/}" ;;
      /dev/disk4s1) printf '<?xml version="1.0"?><plist version="1.0"><dict><key>DeviceIdentifier</key><string>disk4s1</string><key>TotalSize</key><integer>3300000000</integer><key>Content</key><string>Apple_APFS</string></dict></plist>' ;;
      *) return 1 ;;
    esac
  }
  GATE_DISK=disk10s1
  run gate_disk_uuid
  [ "$output" = "size:16121856000:Windows_NTFS" ]
  touch "$WORK/replugged"
  gate_wait_for_volume "size:16121856000:Windows_NTFS" 0
  [ "$GATE_DISK" = "disk11s1" ]
}

@test "drive-gate: the size-and-type fallback refuses to guess between two matching partitions" {
  load_functions
  diskutil() {
    if [[ "$1 $2 $3" == "list -plist external" ]]; then
      printf '<?xml version="1.0"?><plist version="1.0"><dict><key>AllDisks</key><array><string>disk10s1</string><string>disk11s1</string></array></dict></plist>'
      return 0
    fi
    printf '<?xml version="1.0"?><plist version="1.0"><dict><key>DeviceIdentifier</key><string>%s</string><key>TotalSize</key><integer>16121856000</integer><key>Content</key><string>Windows_NTFS</string></dict></plist>' "${3#/dev/}"
  }
  GATE_DISK=disk10s1
  run gate_wait_for_volume "size:16121856000:Windows_NTFS" 0
  [ "$status" -ne 0 ]
}

@test "drive-gate: a re-found device id that fails the ntfsmac regex is rejected" {
  load_functions
  diskutil() { printf '<?xml version="1.0"?><plist version="1.0"><dict><key>DeviceIdentifier</key><string>disk1s1;x</string></dict></plist>'; }
  GATE_DISK=disk10s4
  run gate_wait_for_volume ABCD-1234 0
  [ "$status" -ne 0 ]
}

@test "drive-gate: a prompt discards keys typed earlier and waits for a fresh Enter (macOS bash 3.2)" {
  # Two stale Enters are already waiting; after the drain nothing is left, so the prompt's read hits EOF.
  run /bin/bash -c 'source "$1"; gate_prompt "PLUG" 2>&1; echo "rc=$?"' _ "$SCRIPT" <<< $'\n\n'
  [[ "$output" == *"rc=1"* ]] || false
  [[ "$output" != *"invalid"* ]] || false
}

@test "drive-gate: the final unmount retries a briefly busy volume" {
  load_functions
  printf '#!/bin/sh\nn=$(cat "%s/count" 2>/dev/null || echo 0); n=$((n+1)); echo $n > "%s/count"; [ $n -ge 2 ]\n' "$WORK" "$WORK" > "$WORK/ntfsmac"
  chmod +x "$WORK/ntfsmac"
  GATE_NTFSMAC="$WORK/ntfsmac" GATE_DISK=disk4s2 GATE_RETRY_DELAY=0
  gate_unmount
  [ "$(cat "$WORK/count")" = 2 ]
}

@test "drive-gate: the stale-mount probe passes when a listing returns and fails when it blocks" {
  load_functions
  mkdir -p "$WORK/vol"
  run gate_io_returns "$WORK/vol" 2
  [ "$status" -eq 0 ]
  printf '#!/bin/sh\nsleep 30\n' > "$WORK/hang"
  chmod +x "$WORK/hang"
  GATE_LS="$WORK/hang" run gate_io_returns "$WORK/vol" 1
  [ "$status" -ne 0 ]
}

@test "drive-gate: waiting for the stale mount to clear stops as soon as it is gone" {
  load_functions
  GATE_DISK=disk4s2
  gate_mounted() { [ -e "$WORK/still-mounted" ]; }
  run gate_wait_cleared 0
  [ "$status" -eq 0 ]
  touch "$WORK/still-mounted"
  run gate_wait_cleared 1
  [ "$status" -ne 0 ]
}
