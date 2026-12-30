#!/usr/bin/env bats
# tests/cli/unmount.bats — 2-unmount acceptance (PLAN.md §6).
# Mocks anylinuxfs (records argv) and umount (proves our layer never shells out to it
# directly). Asserts graceful busy/already-unmounted handling and no VM-exit wait.

setup() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  SCRIPT="$REPO_ROOT/cli/commands/unmount.sh"
  STUB_DIR="$(mktemp -d)"
  CALL_LOG="$STUB_DIR/anylinuxfs.calls"

  cat > "$STUB_DIR/anylinuxfs" <<STUB
#!/bin/bash
echo "\$@" >> "$CALL_LOG"
exit 0
STUB
  chmod +x "$STUB_DIR/anylinuxfs"

  cat > "$STUB_DIR/umount" <<STUB
#!/bin/bash
echo "\$@" >> "$STUB_DIR/umount.calls"
exit 0
STUB
  chmod +x "$STUB_DIR/umount"

  export PATH="$STUB_DIR:$PATH"
  export NTFSMAC_SECURITY_STATE_DIR="$STUB_DIR/security-state"
  export NTFSMAC_SKIP_ROOT_CHECK=1
  # No bundled guest here: run as a developer install, the only kind allowed online first boot.
  mkdir -p "$STUB_DIR/dev-guest"
  : > "$STUB_DIR/dev-guest/online-setup-allowed"
  export NTFSMAC_GUEST_ARCHIVE_DIR="$STUB_DIR/dev-guest"
}

teardown() {
  rm -rf "$STUB_DIR"
}

@test "unmounts a bare device by adding /dev/ prefix" {
  run "$SCRIPT" disk2s1
  [ "$status" -eq 0 ]
  run cat "$CALL_LOG"
  [[ "$output" == *"unmount /dev/disk2s1"* ]]
}

@test "unmounts a bare whole-disk device (disk4) by adding /dev/ prefix" {
  run "$SCRIPT" disk4
  [ "$status" -eq 0 ]
  run cat "$CALL_LOG"
  [[ "$output" == *"unmount /dev/disk4"* ]]
}

@test "unmounts a mount point path as-is" {
  run "$SCRIPT" /Volumes/MyDrive
  [ "$status" -eq 0 ]
  run cat "$CALL_LOG"
  [[ "$output" == *"unmount /Volumes/MyDrive"* ]]
}

@test "never passes --wait-for-vm (would risk hanging on a dead VM)" {
  run "$SCRIPT" disk2s1
  [ "$status" -eq 0 ]
  run cat "$CALL_LOG"
  [[ "$output" != *"wait-for-vm"* ]]
}

@test "does not shell out to umount directly (anylinuxfs owns the host unmount)" {
  run "$SCRIPT" disk2s1
  [ "$status" -eq 0 ]
  [ ! -f "$STUB_DIR/umount.calls" ]
}

@test "handles an already-unmounted drive gracefully (anylinuxfs exits 0 with a warning)" {
  cat > "$STUB_DIR/anylinuxfs" <<STUB
#!/bin/bash
echo "\$@" >> "$CALL_LOG"
echo "Drive /dev/disk2s1 no longer mounted but anylinuxfs is still running; try \`anylinuxfs stop\`." >&2
exit 0
STUB
  chmod +x "$STUB_DIR/anylinuxfs"
  run "$SCRIPT" disk2s1
  [ "$status" -eq 0 ]
}

@test "propagates a real unmount failure (e.g. busy) as non-zero" {
  cat > "$STUB_DIR/anylinuxfs" <<STUB
#!/bin/bash
echo "\$@" >> "$CALL_LOG"
echo "device busy" >&2
exit 1
STUB
  chmod +x "$STUB_DIR/anylinuxfs"
  run "$SCRIPT" disk2s1
  [ "$status" -ne 0 ]
}

@test "a wedged anylinuxfs unmount gets killed and reported instead of hanging forever" {
  cat > "$STUB_DIR/anylinuxfs" <<STUB
#!/bin/bash
echo "\$@" >> "$CALL_LOG"
[[ "\$1" == "status" ]] && exit 0
sleep 30
STUB
  chmod +x "$STUB_DIR/anylinuxfs"
  export NTFSMAC_UNMOUNT_TIMEOUT=1
  run "$SCRIPT" disk2s1
  [ "$status" -ne 0 ]
  [[ "$output" == *"no response after 1s"* ]]
}

@test "stops lingering VM session after Finder eject or NoLonger unmount" {
  local count_file="$STUB_DIR/status.count"
  echo "0" > "$count_file"
  cat > "$STUB_DIR/anylinuxfs" <<STUB
#!/bin/bash
echo "\$@" >> "$CALL_LOG"
case "\$1" in
  unmount)
    echo "Drive /dev/disk5s1 no longer mounted but anylinuxfs is still running; try \\\`anylinuxfs stop\\\`." >&2
    exit 0
    ;;
  status)
    n=\$(cat "$count_file")
    echo \$((n + 1)) > "$count_file"
    if [ "\$n" -lt 2 ]; then
      echo "Drive /dev/disk5s1 no longer mounted but anylinuxfs is still running; try \\\`anylinuxfs stop\\\`." >&2
    fi
    exit 0
    ;;
  stop)
    exit 0
    ;;
esac
exit 0
STUB
  chmod +x "$STUB_DIR/anylinuxfs"
  export NTFSMAC_UNMOUNT_WAIT_TIMEOUT=0
  export NTFSMAC_UNMOUNT_STOP_WAIT_TIMEOUT=0
  export NTFSMAC_UNMOUNT_POLL_INTERVAL=0.05

  run "$SCRIPT" disk5s1
  [ "$status" -eq 0 ]
  run cat "$CALL_LOG"
  [[ "$output" == *"unmount /dev/disk5s1"* ]]
  [[ "$output" == *"stop /dev/disk5s1"* ]]
  [[ "$output" != *"--force"* ]]
}

@test "escalates to stop --force when graceful stop leaves session unmounted and running" {
  local count_file="$STUB_DIR/status.count"
  echo "0" > "$count_file"
  cat > "$STUB_DIR/anylinuxfs" <<STUB
#!/bin/bash
echo "\$@" >> "$CALL_LOG"
case "\$1" in
  status)
    n=\$(cat "$count_file")
    echo \$((n + 1)) > "$count_file"
    # Stay unmounted_running until after stop --force (4th status call)
    if [ "\$n" -lt 3 ]; then
      echo "Drive /dev/disk5s1 no longer mounted but anylinuxfs is still running; try \\\`anylinuxfs stop\\\`." >&2
    fi
    exit 0
    ;;
esac
exit 0
STUB
  chmod +x "$STUB_DIR/anylinuxfs"
  export NTFSMAC_UNMOUNT_WAIT_TIMEOUT=0
  export NTFSMAC_UNMOUNT_STOP_WAIT_TIMEOUT=0
  export NTFSMAC_UNMOUNT_POLL_INTERVAL=0.05

  run "$SCRIPT" disk5s1
  [ "$status" -eq 0 ]
  run cat "$CALL_LOG"
  [[ "$output" == *"stop /dev/disk5s1"* ]]
  [[ "$output" == *"stop --force /dev/disk5s1"* ]]
}

@test "fails without stop --force when anylinuxfs unmount exits 0 but share stays mounted" {
  cat > "$STUB_DIR/anylinuxfs" <<STUB
#!/bin/bash
echo "\$@" >> "$CALL_LOG"
if [ "\$1" == "status" ]; then
  echo "/dev/disk5s1 on /Volumes/Drive1 (ntfs-3g, soft) VM[cpus: 2, ram: 1024 MiB]"
  echo "/dev/disk5s2 on /Volumes/Drive2 (ntfs-3g, soft) VM[cpus: 2, ram: 1024 MiB]"
fi
exit 0
STUB
  chmod +x "$STUB_DIR/anylinuxfs"
  run "$SCRIPT" disk5s1
  [ "$status" -ne 0 ]
  [[ "$output" == *"still mounted"* ]]
  run cat "$CALL_LOG"
  [[ "$output" != *"stop"* ]]
}

@test "does not confuse disk5s1 with sibling disk5s2 or disk5s10" {
  cat > "$STUB_DIR/anylinuxfs" <<STUB
#!/bin/bash
echo "\$@" >> "$CALL_LOG"
if [ "\$1" == "status" ]; then
  echo "/dev/disk5s2 on /Volumes/Drive2 (ntfs-3g, soft) VM[cpus: 2, ram: 1024 MiB]"
  echo "/dev/disk5s10 on /Volumes/Drive10 (ntfs-3g, soft) VM[cpus: 2, ram: 1024 MiB]"
  echo "Drive /dev/disk5s10 no longer mounted but anylinuxfs is still running; try \\\`anylinuxfs stop\\\`." >&2
fi
exit 0
STUB
  chmod +x "$STUB_DIR/anylinuxfs"
  run "$SCRIPT" disk5s1
  [ "$status" -eq 0 ]
  run cat "$CALL_LOG"
  [[ "$output" != *"stop"* ]]
}

@test "fails loudly when lingering session survives even stop --force" {
  cat > "$STUB_DIR/anylinuxfs" <<STUB
#!/bin/bash
echo "\$@" >> "$CALL_LOG"
if [ "\$1" == "status" ]; then
  echo "Drive /dev/disk5s1 no longer mounted but anylinuxfs is still running; try \\\`anylinuxfs stop\\\`." >&2
fi
exit 0
STUB
  chmod +x "$STUB_DIR/anylinuxfs"
  export NTFSMAC_UNMOUNT_WAIT_TIMEOUT=0
  export NTFSMAC_UNMOUNT_STOP_WAIT_TIMEOUT=0
  export NTFSMAC_UNMOUNT_POLL_INTERVAL=0.05

  run "$SCRIPT" disk5s1
  [ "$status" -ne 0 ]
  [[ "$output" == *"failed to stop lingering VM session"* ]]
}

@test "rejects missing argument" {
  run "$SCRIPT"
  [ "$status" -ne 0 ]
}

@test "rejects a garbage target instead of faking success (e.g. a mistyped 'help')" {
  run "$SCRIPT" help
  [ "$status" -ne 0 ]
  [[ "$output" == *"invalid target"* ]] || false
  [ ! -f "$CALL_LOG" ]
}

@test "no target given: lists currently mounted drives and unmounts the chosen one" {
  cat > "$STUB_DIR/mount" <<STUB
#!/bin/bash
echo "192.168.127.2:/export/a on /Volumes/MyDrive (nfs, nodev, nosuid, mounted by test)"
echo "192.168.127.2:/export/b on /Volumes/OtherDrive (nfs, nodev, nosuid, mounted by test)"
STUB
  chmod +x "$STUB_DIR/mount"

  run "$SCRIPT" <<< "2"
  [ "$status" -eq 0 ]
  run cat "$CALL_LOG"
  [[ "$output" == *"unmount /Volumes/OtherDrive"* ]]
}

@test "no target given, nothing mounted: clear message, no anylinuxfs call" {
  cat > "$STUB_DIR/mount" <<STUB
#!/bin/bash
exit 0
STUB
  chmod +x "$STUB_DIR/mount"

  run "$SCRIPT"
  [ "$status" -ne 0 ]
  [[ "$output" == *"nothing is currently mounted"* ]]
  [ ! -f "$CALL_LOG" ]
}

@test "no target given, cancel with 'q': does not unmount anything" {
  cat > "$STUB_DIR/mount" <<STUB
#!/bin/bash
echo "192.168.127.2:/export/a on /Volumes/MyDrive (nfs, nodev, nosuid, mounted by test)"
STUB
  chmod +x "$STUB_DIR/mount"

  run "$SCRIPT" <<< "q"
  [ "$status" -ne 0 ]
  [[ "$output" == *"cancelled"* ]]
  [ ! -f "$CALL_LOG" ]
}

@test "self-elevates via sudo when not root so PF teardown and unmount succeed" {
  cat > "$STUB_DIR/sudo" <<STUB
#!/bin/bash
echo "\$@" >> "$STUB_DIR/sudo.calls"
exit 0
STUB
  chmod +x "$STUB_DIR/sudo"

  unset NTFSMAC_SKIP_ROOT_CHECK
  run "$SCRIPT" disk2s1
  [ "$status" -eq 0 ]
  [ -f "$STUB_DIR/sudo.calls" ]
  run cat "$STUB_DIR/sudo.calls"
  [[ "$output" == *"unmount.sh"* ]]
  [[ "$output" == *"disk2s1"* ]]
  [ ! -f "$CALL_LOG" ]
}

