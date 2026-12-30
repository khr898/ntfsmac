#!/usr/bin/env bats
# tests/cli/mount.bats — 2-mount acceptance (PLAN.md §6, L1, L3, L6).
# Mocks anylinuxfs (records argv) and mount_nfs (proves our layer never shells out to it
# directly — anylinuxfs owns the host NFS mount internally, see cli/lib/nfs-mount.sh).

setup() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  SCRIPT="$REPO_ROOT/cli/commands/mount.sh"
  STUB_DIR="$(mktemp -d)"
  CALL_LOG="$STUB_DIR/anylinuxfs.calls"

  cat > "$STUB_DIR/anylinuxfs" <<STUB
#!/bin/bash
echo "\$@" >> "$CALL_LOG"
[[ -n "\${ALFS_PASSPHRASE+x}" ]] && printf '%s\n' "\$ALFS_PASSPHRASE" >> "$STUB_DIR/anylinuxfs.passphrase"
exit 0
STUB
  chmod +x "$STUB_DIR/anylinuxfs"

  cat > "$STUB_DIR/mount_nfs" <<STUB
#!/bin/bash
echo "\$@" >> "$STUB_DIR/mount_nfs.calls"
exit 0
STUB
  chmod +x "$STUB_DIR/mount_nfs"

  cat > "$STUB_DIR/diskutil" <<STUB
#!/bin/bash
echo "\$@" >> "$STUB_DIR/diskutil.calls"
exit 1
STUB
  chmod +x "$STUB_DIR/diskutil"

  export PATH="$STUB_DIR:$PATH"
  export NTFSMAC_SKIP_ROOT_CHECK=1
  export NTFSMAC_SECURITY_STATE_DIR="$STUB_DIR/security-state"
  export HOME="$STUB_DIR/home"
  mkdir -p "$HOME/.anylinuxfs/alpine"
  # No bundled guest here: run as a developer install, the only kind allowed online first boot.
  mkdir -p "$STUB_DIR/dev-guest"
  : > "$STUB_DIR/dev-guest/online-setup-allowed"
  export NTFSMAC_GUEST_ARCHIVE_DIR="$STUB_DIR/dev-guest"
  export NTFSMAC_UPSTREAM_ANYLINUXFS_CELLARS="$STUB_DIR/no-such-cellar"
  # Every other test in this file stubs anylinuxfs's exit code directly and isn't testing the
  # independent post-mount NFS-presence check — this repo's real `mount` table is out of scope
  # for those. The two dedicated tests for that check below unset this and stub `mount` too.
  export NTFSMAC_SKIP_MOUNT_VERIFY=1
}

teardown() {
  rm -rf "$STUB_DIR"
}

@test "mounts a valid device with soft NFS mode, hard never emitted" {
  run "$SCRIPT" disk2s1
  [ "$status" -eq 0 ]
  [ -f "$CALL_LOG" ]
  run cat "$CALL_LOG"
  [[ "$output" == *"soft"* ]] || false
  [[ "$output" != *"hard"* ]] || false
  [[ "$output" == *"/dev/disk2s1"* ]] || false
  [[ "$output" == *"--net-helper vmnet"* ]]
}

@test "rejects invalid device before ever invoking anylinuxfs" {
  run "$SCRIPT" "disk2s1; rm -rf /"
  [ "$status" -ne 0 ]
  [ ! -f "$CALL_LOG" ]
}

@test "does not shell out to mount_nfs directly (anylinuxfs owns the host NFS mount)" {
  run "$SCRIPT" disk2s1
  [ "$status" -eq 0 ]
  [ ! -f "$STUB_DIR/mount_nfs.calls" ]
}

@test "propagates anylinuxfs failure as a non-zero exit" {
  cat > "$STUB_DIR/anylinuxfs" <<STUB
#!/bin/bash
echo "\$@" >> "$CALL_LOG"
exit 1
STUB
  chmod +x "$STUB_DIR/anylinuxfs"
  run "$SCRIPT" disk2s1
  [ "$status" -ne 0 ]
}

@test "passes a custom mount point through when given" {
  run "$SCRIPT" disk2s1 /Volumes/MyDrive
  [ "$status" -eq 0 ]
  run cat "$CALL_LOG"
  [[ "$output" == *"/Volumes/MyDrive"* ]]
}

@test "absent --read-only keeps plain soft NFS options" {
  run "$SCRIPT" disk2s1 < /dev/null
  [ "$status" -eq 0 ]
  run cat "$CALL_LOG"
  [[ "$output" == *"--nfs-options soft,nosuid,nodev"* ]] || false
  [[ "$output" != *"--nfs-options soft,ro"* ]] || false
  [[ "$output" != *",ro"* ]]
}

@test "--read-only appends ro to --nfs-options, client-side enforcement" {
  run "$SCRIPT" --read-only disk2s1 < /dev/null
  [ "$status" -eq 0 ]
  run cat "$CALL_LOG"
  [[ "$output" == *"--nfs-options soft,ro,nosuid,nodev"* ]]
}

@test "BitLocker recovery key reaches anylinuxfs as ALFS_PASSPHRASE, never argv or a key file" {
  local recovery_key="111111-222222-333333-444444-555555-666666-777777-888888"
  run "$SCRIPT" --bitlocker-credential-stdin disk2s1 <<< "$recovery_key"
  [ "$status" -eq 0 ]
  run cat "$CALL_LOG"
  [[ "$output" != *"--key-file"* ]] || false
  [[ "$output" != *"$recovery_key"* ]] || false
  run cat "$STUB_DIR/anylinuxfs.passphrase"
  [ "$output" == "$recovery_key" ]
}

@test "a mount without a credential passes no ALFS_PASSPHRASE" {
  run "$SCRIPT" disk2s1 < /dev/null
  [ "$status" -eq 0 ]
  [ ! -e "$STUB_DIR/anylinuxfs.passphrase" ]
}

@test "empty BitLocker recovery key is rejected before invoking anylinuxfs" {
  run "$SCRIPT" --bitlocker-credential-stdin disk2s1 <<< ""
  [ "$status" -ne 0 ]
  [[ "$output" == *"invalid or empty BitLocker password or recovery key"* ]] || false
  [ ! -f "$CALL_LOG" ]
}

@test "GUI mode fails closed when the encryption probe fails" {
  cat > "$STUB_DIR/anylinuxfs" <<'STUB'
#!/bin/bash
exit 1
STUB
  chmod +x "$STUB_DIR/anylinuxfs"
  run "$SCRIPT" --credential-required-error disk4s1
  [ "$status" -ne 0 ]
  [[ "$output" == *"BITLOCKER_PROBE_FAILED"* ]]
}

@test "GUI mode returns a credential-required result instead of blocking on BitLocker prompt" {
  cat > "$STUB_DIR/anylinuxfs" <<STUB
#!/bin/bash
if [[ "\$1" == "list" ]]; then
  echo '   1:                  BitLocker Encrypted                3.0 TB     disk4s1'
  exit 0
fi
echo "\$@" >> "$CALL_LOG"
[[ -n "\${ALFS_PASSPHRASE+x}" ]] && printf '%s\n' "\$ALFS_PASSPHRASE" >> "$STUB_DIR/anylinuxfs.passphrase"
exit 0
STUB
  chmod +x "$STUB_DIR/anylinuxfs"
  run "$SCRIPT" --credential-required-error disk4s1
  [ "$status" -ne 0 ]
  [[ "$output" == *"BITLOCKER_CREDENTIAL_REQUIRED"* ]] || false
  [ ! -f "$CALL_LOG" ]
}

@test "GUI mode returns a credential-required result for whole-disk BitLocker drive (disk4 on row 0)" {
  cat > "$STUB_DIR/anylinuxfs" <<STUB
#!/bin/bash
if [[ "\$1" == "list" ]]; then
  echo '   0:                  BitLocker                        *16.1 GB    disk4'
  exit 0
fi
echo "\$@" >> "$CALL_LOG"
exit 0
STUB
  chmod +x "$STUB_DIR/anylinuxfs"
  run "$SCRIPT" --credential-required-error disk4
  [ "$status" -ne 0 ]
  [[ "$output" == *"BITLOCKER_CREDENTIAL_REQUIRED"* ]] || false
  [ ! -f "$CALL_LOG" ]
}

@test "GUI mode returns a credential-required result for whole-disk BitLocker drive with touching asterisk (disk4 on row 0)" {
  cat > "$STUB_DIR/anylinuxfs" <<STUB
#!/bin/bash
if [[ "\$1" == "list" ]]; then
  echo '   0:                  BitLocker SECUREDRIVE USB ...*16.1 GB    disk4'
  exit 0
fi
echo "\$@" >> "$CALL_LOG"
exit 0
STUB
  chmod +x "$STUB_DIR/anylinuxfs"
  run "$SCRIPT" --credential-required-error disk4
  [ "$status" -ne 0 ]
  [[ "$output" == *"BITLOCKER_CREDENTIAL_REQUIRED"* ]] || false
  [ ! -f "$CALL_LOG" ]
}

@test "BitLocker recovery key works with whole-disk device (disk4)" {
  local recovery_key="111111-222222-333333-444444-555555-666666-777777-888888"
  run "$SCRIPT" --bitlocker-credential-stdin disk4 <<< "$recovery_key"
  [ "$status" -eq 0 ]
  run cat "$CALL_LOG"
  [[ "$output" == *"mount /dev/disk4"* ]] || false
  [[ "$output" != *"--key-file"* ]] || false
  run cat "$STUB_DIR/anylinuxfs.passphrase"
  [ "$output" == "$recovery_key" ]
}

@test "interactive CLI prompt captures BitLocker credential when stdin is a terminal" {
  cat > "$STUB_DIR/anylinuxfs" <<STUB
#!/bin/bash
if [[ "\$1" == "list" ]]; then
  echo '   1:                  BitLocker Encrypted                3.0 TB     disk4s1'
  exit 0
fi
echo "\$@" >> "$CALL_LOG"
[[ -n "\${ALFS_PASSPHRASE+x}" ]] && printf '%s\n' "\$ALFS_PASSPHRASE" >> "$STUB_DIR/anylinuxfs.passphrase"
exit 0
STUB
  chmod +x "$STUB_DIR/anylinuxfs"
  python3 -c "
import pty, os, subprocess
master, slave = pty.openpty()
proc = subprocess.Popen(['$SCRIPT', 'disk4s1'], stdin=slave, stdout=slave, stderr=slave)
os.close(slave)
buf = b''
import select
while b'Enter BitLocker' not in buf:
    # Fail, never hang, if the prompt doesn't come (the script exited or is stuck).
    if not select.select([master], [], [], 30)[0]:
        raise SystemExit('no BitLocker prompt within 30s: ' + buf.decode(errors='replace'))
    try:
        chunk = os.read(master, 1024)
    except OSError:
        chunk = b''
    if not chunk:
        raise SystemExit('script exited before the BitLocker prompt: ' + buf.decode(errors='replace'))
    buf += chunk
os.write(master, b'test-interactive-key\n')
# Keep reading until the script exits: a pty nobody reads fills up and blocks the writer.
while True:
    try:
        if not os.read(master, 1024):
            break
    except OSError:
        break
proc.wait(timeout=30)
os.close(master)
"
  run cat "$CALL_LOG"
  [[ "$output" != *"--key-file"* ]] || false
  [[ "$output" != *"test-interactive-key"* ]] || false
  run cat "$STUB_DIR/anylinuxfs.passphrase"
  [ "$output" == "test-interactive-key" ]
}



# Throughput tuning (PLAN.md L8 owner-override, default-on): rsize/wsize/readahead are
# always appended to --nfs-options — not opt-in. Near-zero risk (transfer-unit size +
# read-ahead; kernel auto-negotiates down; no integrity path), documented as the explicit
# L8 override in README + docs/dev/PLAN.md. See throughput-tuning.tdd.md.
@test "always appends rsize/wsize/readahead tuning (default mount)" {
  run "$SCRIPT" disk2s1
  [ "$status" -eq 0 ]
  run cat "$CALL_LOG"
  [[ "$output" == *"rsize=1048576"* ]] || false
  [[ "$output" == *"wsize=1048576"* ]] || false
  [[ "$output" == *"readahead=16"* ]] || false
  # rsize == wsize: macOS mount_nfs warns on a high wsize/rsize ratio ("unexpected readahead
  # RPCs"); keep them equal.
  [[ "$output" == *"rsize=1048576,wsize=1048576"* ]]
}

@test "tuning is present alongside --read-only (soft,ro,...,rsize=...)" {
  run "$SCRIPT" --read-only disk2s1
  [ "$status" -eq 0 ]
  run cat "$CALL_LOG"
  [[ "$output" == *"--nfs-options soft,ro,"* ]] || false
  [[ "$output" == *"rsize=1048576"* ]] || false
  [[ "$output" == *"wsize=1048576"* ]] || false
  [[ "$output" == *"readahead=16"* ]]
}

@test "auto-ejects the partition from macOS before mounting (diskutil unmount, not eject)" {
  run "$SCRIPT" disk2s1
  [ "$status" -eq 0 ]
  [ -f "$STUB_DIR/diskutil.calls" ]
  run cat "$STUB_DIR/diskutil.calls"
  [[ "$output" == "unmount /dev/disk2s1" ]]
}

@test "a diskutil unmount failure (wasn't mounted by macOS) doesn't block the real mount" {
  run "$SCRIPT" disk2s1
  [ "$status" -eq 0 ]
  [ -f "$CALL_LOG" ]
}

@test "waits while another app holds macOS's own mount, then mounts once it lets go" {
  cat > "$STUB_DIR/diskutil" <<STUB
#!/bin/bash
echo "\$@" >> "$STUB_DIR/diskutil.calls"
n=\$(wc -l < "$STUB_DIR/diskutil.calls")
if (( n < 3 )); then
  echo "Volume Data on disk2s1 failed to unmount: dissented by PID 532 (/Applications/Example Scanner.app/Contents/MacOS/scand)"
  exit 1
fi
echo "Volume Data on disk2s1 unmounted"
exit 0
STUB
  chmod +x "$STUB_DIR/diskutil"
  export NTFSMAC_NATIVE_RELEASE_POLL=0
  run "$SCRIPT" disk2s1
  [ "$status" -eq 0 ]
  [[ "$output" == *"held by scand"* ]] || false
  [ "$(wc -l < "$STUB_DIR/diskutil.calls" | tr -d ' ')" -eq 3 ]
  [ -f "$CALL_LOG" ]
}

@test "an app that never lets go of macOS's mount fails clearly, before anylinuxfs runs" {
  cat > "$STUB_DIR/diskutil" <<STUB
#!/bin/bash
echo "\$@" >> "$STUB_DIR/diskutil.calls"
echo "Volume Data on disk2s1 failed to unmount: dissented by PID 532 (/Applications/Example Scanner.app/Contents/MacOS/scand)"
exit 1
STUB
  chmod +x "$STUB_DIR/diskutil"
  export NTFSMAC_NATIVE_RELEASE_POLL=0 NTFSMAC_NATIVE_RELEASE_TRIES=4
  run "$SCRIPT" disk2s1
  [ "$status" -ne 0 ]
  [[ "$output" == *"scand"* ]] || false
  [[ "$output" == *"read-only"* ]] || false
  [ "$(wc -l < "$STUB_DIR/diskutil.calls" | tr -d ' ')" -eq 4 ]
  ! grep -q '^mount ' "$CALL_LOG" 2>/dev/null
}

@test "no device given: lists compatible drives and mounts the chosen one" {
  cat > "$STUB_DIR/anylinuxfs" <<STUB
#!/bin/bash
if [[ "\$1" == "list" ]]; then
  echo "   1:                        ntfs MyDrive                  100.0 GB   disk2s1"
  echo "   2:                        ext4 OtherDrive                32.0 GB   disk3s2"
  exit 0
fi
echo "\$@" >> "$CALL_LOG"
exit 0
STUB
  chmod +x "$STUB_DIR/anylinuxfs"

  run "$SCRIPT" <<< "2"
  [ "$status" -eq 0 ]
  run cat "$CALL_LOG"
  [[ "$output" == *"/dev/disk3s2"* ]]
}

@test "no device given, no compatible drives: clear message, no anylinuxfs mount call" {
  run "$SCRIPT"
  [ "$status" -ne 0 ]
  [[ "$output" == *"no compatible drives found"* ]]
  # CALL_LOG may contain the picker's own "list --microsoft" probe; it must never contain
  # an actual "mount" invocation.
  [[ "$(cat "$CALL_LOG" 2>/dev/null)" != *"mount"* ]]
}

@test "no device given, empty input at the prompt: cancels without mounting" {
  cat > "$STUB_DIR/anylinuxfs" <<STUB
#!/bin/bash
if [[ "\$1" == "list" ]]; then
  echo "   1:                        ntfs MyDrive                  100.0 GB   disk2s1"
  exit 0
fi
echo "\$@" >> "$CALL_LOG"
exit 0
STUB
  chmod +x "$STUB_DIR/anylinuxfs"

  run "$SCRIPT" <<< ""
  [ "$status" -ne 0 ]
  [[ "$output" == *"cancelled"* ]]
  [ ! -f "$CALL_LOG" ]
}

@test "first run: prints a one-time-setup notice when no Alpine cache exists" {
  rm -rf "$HOME/.anylinuxfs"
  run "$SCRIPT" disk2s1
  [ "$status" -eq 0 ]
  [[ "$output" == *"first run"* ]]
}

@test "legacy cache: prints the side-by-side migration notice rather than a first-run notice" {
  run "$SCRIPT" disk2s1
  [ "$status" -eq 0 ]
  [[ "$output" != *"first run"* ]]
  [[ "$output" == *"guest runtime is missing"* ]]
  [[ "$output" == *"one-time, ~1-2 min"* ]]
}

@test "treats a false 'success' as failure when anylinuxfs exits 0 but no NFS mount actually exists" {
  unset NTFSMAC_SKIP_MOUNT_VERIFY
  cat > "$STUB_DIR/mount" <<'STUB'
#!/bin/bash
exit 0
STUB
  chmod +x "$STUB_DIR/mount"
  run "$SCRIPT" disk2s1
  [ "$status" -ne 0 ]
  [[ "$output" == *"no NFS mount is present"* ]]
}

@test "real success: anylinuxfs exits 0 and an NFS mount is actually present" {
  unset NTFSMAC_SKIP_MOUNT_VERIFY
  cat > "$STUB_DIR/mount" <<'STUB'
#!/bin/bash
echo "192.168.127.2:/export/a on /Volumes/MyDrive (nfs, nodev, nosuid)"
STUB
  chmod +x "$STUB_DIR/mount"
  run "$SCRIPT" disk2s1
  [ "$status" -eq 0 ]
  [[ "$output" == *"mounted"* ]]
}

@test "a wedged anylinuxfs mount gets killed and reported instead of hanging forever" {
  cat > "$STUB_DIR/anylinuxfs" <<STUB
#!/bin/bash
echo "\$@" >> "$CALL_LOG"
sleep 30
STUB
  chmod +x "$STUB_DIR/anylinuxfs"
  export NTFSMAC_MOUNT_TIMEOUT=1
  run "$SCRIPT" disk2s1
  [ "$status" -ne 0 ]
  [[ "$output" == *"no response after 1s"* ]]
}

@test "a VPN-captured vmnet endpoint is repaired before the backend NFS readiness check" {
  export NTFSMAC_SECURITY_BRIDGE_CANDIDATES_FILE="$STUB_DIR/bridge-candidates"
  export NTFSMAC_PFCTL_BIN="$STUB_DIR/pfctl"
  export NTFSMAC_ROUTE_BIN="$STUB_DIR/route"
  export NTFSMAC_DEFAULT_INTERFACE_OVERRIDE="utun4"
  export NTFSMAC_SECURITY_RESOLVED_IP_OVERRIDE="172.27.1.2"
  export NTFSMAC_SECURITY_BRIDGE_INTERFACE_OVERRIDE="bridge100"
  export NTFSMAC_SECURITY_STATUS_OUTPUT="/dev/disk2s1 on /Volumes/Test (ntfs-3g, soft) VM[cpus: 1, ram: 512 MiB]"
  export NTFSMAC_SECURITY_MOUNT_OUTPUT="disk2s1.local:/mnt/Test on /Volumes/Test (nfs, soft)"
  export NTFSMAC_SECURITY_NFSSTAT_OUTPUT="/Volumes/Test from disk2s1.local:/mnt/Test
  -- Current mount parameters:
     NFS parameters: vers=3,tcp,soft,port=2049,mountport=32767"
  export PFCTL_LOG="$STUB_DIR/pfctl.calls"

  cat > "$NTFSMAC_PFCTL_BIN" <<STUB
#!/bin/bash
printf '%s\n' "\$*" >> "$PFCTL_LOG"
if [[ "\$*" == "-sr" ]]; then
  echo 'anchor "com.apple/*" all'
elif [[ "\$*" == "-E" ]]; then
  echo 'Token : A1B2C3D4'
elif [[ "\$1" == "-a" && "\$3" == "-f" ]]; then
  touch "$STUB_DIR/pf-loaded"
elif [[ "\$1" == "-a" && "\$3" == "-sr" ]]; then
  echo 'pass out quick label ntfsmac-disk2s1-nfs'
  echo 'block drop quick label ntfsmac-disk2s1-egress-block'
  echo 'block drop quick label ntfsmac-disk2s1-ingress-block'
fi
exit 0
STUB
  cat > "$NTFSMAC_ROUTE_BIN" <<STUB
#!/bin/bash
printf '%s\n' "\$*" >> "$STUB_DIR/route.calls"
if [[ "\$1 \$2 \$3" == "-n get 172.27.1.2" ]]; then
  [[ -f "$STUB_DIR/route-added" ]] && echo 'interface: bridge100' || echo 'interface: utun4'
elif [[ "\$1 \$2" == "-n get" && "\$3" == "default" ]]; then
  echo 'interface: utun4'
elif [[ "\$1 \$2" == "add -host" ]]; then
  touch "$STUB_DIR/route-added"
fi
exit 0
STUB
  cat > "$STUB_DIR/anylinuxfs" <<STUB
#!/bin/bash
echo "\$@" >> "$CALL_LOG"
if [[ "\$1" == "mount" ]]; then
  printf 'bridge100|172.27.1.2|172.27.1.0/30\n' > "$NTFSMAC_SECURITY_BRIDGE_CANDIDATES_FILE"
  for _ in {1..100}; do
    if [[ -f "$STUB_DIR/pf-loaded" && -f "$STUB_DIR/route-added" ]]; then
      echo '/dev/disk2s1 was mounted as /Volumes/Test'
      exit 0
    fi
    sleep 0.02
  done
  echo 'backend reached NFS check before transport preparation' >&2
  exit 55
fi
exit 0
STUB
  chmod +x "$NTFSMAC_PFCTL_BIN" "$NTFSMAC_ROUTE_BIN" "$STUB_DIR/anylinuxfs"

  run "$SCRIPT" --fs-driver ntfs-3g disk2s1
  [ "$status" -eq 0 ]
  [[ "$output" == *"security_prepare=enforced reason=PREMOUNT_TRANSPORT_MEASURED"* ]]
  [[ "$output" == *"security_overall=enforced reason=SECURITY_ENFORCED"* ]]
  run cat "$STUB_DIR/route.calls"
  [[ "$output" == *"add -host 172.27.1.2 -interface bridge100"* ]]
  [[ "$output" != *"delete default"* ]]
  run grep -c '^-E$' "$PFCTL_LOG"
  [ "$output" -eq 1 ]
  run grep -F 'route_owned=1' "$NTFSMAC_SECURITY_STATE_DIR/disk2s1.state"
  [ "$status" -eq 0 ]
}

@test "auto-passes --ignore-permissions for an ext drive on the direct path (probed fstype)" {
  # mount.sh probes fs_type_for_device when no --fs-driver is given; an ext drive needs
  # --ignore-permissions so the NFS export gets all_squash and the macOS user can write past
  # ext's Unix ownership. The probe reuses list_mountable_drives, so the stub must answer `list`.
  cat > "$STUB_DIR/anylinuxfs" <<STUB
#!/bin/bash
if [[ "\$1" == "list" ]]; then
  printf '%s\n' '   1:                       Linux Filesystem MyVol        31.5 GB    disk4s1'
  exit 0
fi
echo "\$@" >> "$CALL_LOG"
exit 0
STUB
  chmod +x "$STUB_DIR/anylinuxfs"

  run "$SCRIPT" disk4s1
  [ "$status" -eq 0 ]
  run cat "$CALL_LOG"
  [[ "$output" == *"--ignore-permissions"* ]]
}

@test "does not pass --ignore-permissions for an NTFS drive on the direct path" {
  # NTFS must NOT get all_squash — ntfs-3g already remaps uid/gid, and the user instruction is
  # "do not change on the NTFS part". A probed ntfs fstype leaves --ignore-permissions off.
  cat > "$STUB_DIR/anylinuxfs" <<STUB
#!/bin/bash
if [[ "\$1" == "list" ]]; then
  printf '%s\n' '   1:       Microsoft Basic Data MyDrive                100.0 GB   disk2s1'
  exit 0
fi
echo "\$@" >> "$CALL_LOG"
exit 0
STUB
  chmod +x "$STUB_DIR/anylinuxfs"

  run "$SCRIPT" disk2s1
  [ "$status" -eq 0 ]
  run cat "$CALL_LOG"
  [[ "$output" != *"--ignore-permissions"* ]]
}

@test "explicit --ignore-permissions flag is forwarded to anylinuxfs and skips the probe" {
  # The GUI helper passes --ignore-permissions for ext (its signal that the drive is ext-family,
  # avoiding a second `anylinuxfs list` probe). mount.sh must forward it as-is.
  cat > "$STUB_DIR/anylinuxfs" <<STUB
#!/bin/bash
echo "\$@" >> "$CALL_LOG"
exit 0
STUB
  chmod +x "$STUB_DIR/anylinuxfs"

  run "$SCRIPT" --ignore-permissions disk4s1
  [ "$status" -eq 0 ]
  run cat "$CALL_LOG"
  [[ "$output" == *"--ignore-permissions"* ]]
}

@test "picker-chosen ext drive gets --ignore-permissions (no extra probe)" {
  # Picker already has the fstype column from list_mountable_drives, so it does not re-probe;
  # it threads the fstype straight into the --ignore-permissions decision.
  cat > "$STUB_DIR/anylinuxfs" <<STUB
#!/bin/bash
if [[ "\$1" == "list" ]]; then
  printf '%s\n' \
    '   1:                        ntfs WinVol                      100.0 GB   disk2s1' \
    '   2:                       ext4 LinuxVol                      50.0 GB   disk3s2'
  exit 0
fi
echo "\$@" >> "$CALL_LOG"
exit 0
STUB
  chmod +x "$STUB_DIR/anylinuxfs"

  run "$SCRIPT" <<< "2"
  [ "$status" -eq 0 ]
  run cat "$CALL_LOG"
  [[ "$output" == *"/dev/disk3s2"* ]]
  [[ "$output" == *"--ignore-permissions"* ]]
}

@test "self-elevates via sudo when not root, instead of erroring or hitting anylinuxfs's cryptic probe error" {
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
  [[ "$output" == *"mount.sh"* ]]
  [[ "$output" == *"disk2s1"* ]]
  [ ! -f "$CALL_LOG" ]
}

@test "mount fails with clear fatal error when Alpine runtime metadata is missing" {
  local isolated_cli="$STUB_DIR/isolated-cli"
  mkdir -p "$isolated_cli/commands" "$isolated_cli/lib"
  cp "$REPO_ROOT/cli/commands/mount.sh" "$isolated_cli/commands/"
  cp "$REPO_ROOT/cli/lib/validate-device.sh" "$isolated_cli/lib/"
  cp "$REPO_ROOT/cli/lib/install-tree-check.sh" "$isolated_cli/lib/"
  cp "$REPO_ROOT/cli/lib/nfs-mount.sh" "$isolated_cli/lib/"
  cp "$REPO_ROOT/cli/lib/vm-sizing.sh" "$isolated_cli/lib/"
  cp "$REPO_ROOT/cli/lib/run-with-progress.sh" "$isolated_cli/lib/"
  cp "$REPO_ROOT/cli/lib/resolve-vendor-bin.sh" "$isolated_cli/lib/"
  cp "$REPO_ROOT/cli/lib/list-drives.sh" "$isolated_cli/lib/"
  cp "$REPO_ROOT/cli/lib/interactive-select.sh" "$isolated_cli/lib/"
  cp "$REPO_ROOT/cli/lib/security-transaction.sh" "$isolated_cli/lib/"
  cp "$REPO_ROOT/cli/lib/pf-anchor.sh" "$isolated_cli/lib/"
  cp "$REPO_ROOT/cli/lib/pf-teardown.sh" "$isolated_cli/lib/"
  cp "$REPO_ROOT/cli/lib/route-guard.sh" "$isolated_cli/lib/"
  cp "$REPO_ROOT/cli/lib/runtime-alpine.sh" "$isolated_cli/lib/"
  # Deliberately do NOT copy lock.sh or sources.lock
  chmod +x "$isolated_cli/commands/mount.sh"

  run "$isolated_cli/commands/mount.sh" disk2s1
  [ "$status" -ne 0 ]
  [[ "$output" == *"FATAL"* ]]
  [[ "$output" == *"pinned Alpine runtime metadata is missing"* ]]
  [[ "$output" == *"lock.sh"* ]]
}

@test "mount with --preserve-private-relay skips pfctl -E but preserves exact VPN-bypass route" {
  export NTFSMAC_SECURITY_BRIDGE_CANDIDATES_FILE="$STUB_DIR/bridge-candidates"
  export NTFSMAC_PFCTL_BIN="$STUB_DIR/pfctl"
  export NTFSMAC_ROUTE_BIN="$STUB_DIR/route"
  export NTFSMAC_DEFAULT_INTERFACE_OVERRIDE="utun4"
  export NTFSMAC_SECURITY_RESOLVED_IP_OVERRIDE="172.27.1.2"
  export NTFSMAC_SECURITY_BRIDGE_INTERFACE_OVERRIDE="bridge100"
  export NTFSMAC_SECURITY_STATUS_OUTPUT="/dev/disk2s1 on /Volumes/Test (ntfs-3g, soft) VM[cpus: 1, ram: 512 MiB]"
  export NTFSMAC_SECURITY_MOUNT_OUTPUT="disk2s1.local:/mnt/Test on /Volumes/Test (nfs, soft)"
  export NTFSMAC_SECURITY_NFSSTAT_OUTPUT="/Volumes/Test from disk2s1.local:/mnt/Test
  -- Current mount parameters:
     NFS parameters: vers=3,tcp,soft,port=2049,mountport=32767"
  export PFCTL_LOG="$STUB_DIR/pfctl.calls"

  cat > "$NTFSMAC_PFCTL_BIN" <<STUB
#!/bin/bash
printf '%s\n' "\$*" >> "$PFCTL_LOG"
exit 0
STUB
  cat > "$NTFSMAC_ROUTE_BIN" <<STUB
#!/bin/bash
printf '%s\n' "\$*" >> "$STUB_DIR/route.calls"
if [[ "\$1 \$2 \$3" == "-n get 172.27.1.2" ]]; then
  [[ -f "$STUB_DIR/route-added" ]] && echo 'interface: bridge100' || echo 'interface: utun4'
elif [[ "\$1 \$2" == "-n get" && "\$3" == "default" ]]; then
  echo 'interface: utun4'
elif [[ "\$1 \$2" == "add -host" ]]; then
  touch "$STUB_DIR/route-added"
fi
exit 0
STUB
  cat > "$STUB_DIR/anylinuxfs" <<STUB
#!/bin/bash
echo "\$@" >> "$CALL_LOG"
if [[ "\$1" == "mount" ]]; then
  printf 'bridge100|172.27.1.2|172.27.1.0/30\n' > "$NTFSMAC_SECURITY_BRIDGE_CANDIDATES_FILE"
  for _ in {1..100}; do
    if [[ -f "$STUB_DIR/route-added" ]]; then
      echo '/dev/disk2s1 was mounted as /Volumes/Test'
      exit 0
    fi
    sleep 0.02
  done
  echo 'backend reached NFS check before transport preparation' >&2
  exit 55
fi
exit 0
STUB
  chmod +x "$NTFSMAC_PFCTL_BIN" "$NTFSMAC_ROUTE_BIN" "$STUB_DIR/anylinuxfs"

  run "$SCRIPT" --preserve-private-relay --fs-driver ntfs-3g disk2s1
  [ "$status" -eq 0 ]
  [[ "$output" == *"security_prepare=enforced reason=PREMOUNT_TRANSPORT_MEASURED"* ]]
  [[ "$output" == *"security_pf_policy=notRequired reason=PF_PRESERVED_PRIVATE_RELAY"* ]]
  [[ "$output" == *"security_overall=enforced reason=SECURITY_ENFORCED"* ]]
  run cat "$STUB_DIR/route.calls"
  [[ "$output" == *"add -host 172.27.1.2 -interface bridge100"* ]]
  [ ! -f "$PFCTL_LOG" ]
  run grep -F 'route_owned=1' "$NTFSMAC_SECURITY_STATE_DIR/disk2s1.state"
  [ "$status" -eq 0 ]
  run grep -F 'pf_token=' "$NTFSMAC_SECURITY_STATE_DIR/disk2s1.state"
  [ "$output" = "pf_token=" ]
}

@test "mount retries and succeeds when anylinuxfs encounters initial lock contention" {
  export NTFSMAC_SKIP_MOUNT_VERIFY="1"
  local attempts_file="$STUB_DIR/mount_attempts"
  echo "0" > "$attempts_file"

  cat > "$STUB_DIR/anylinuxfs" <<STUB
#!/bin/bash
if [[ "\$1" == "mount" ]]; then
  count=\$(cat "$attempts_file")
  count=\$((count + 1))
  echo "\$count" > "$attempts_file"
  if [[ "\$count" -eq 1 ]]; then
    echo "Error: another instance is already running" >&2
    exit 1
  fi
  echo '/dev/disk2s1 was mounted as /Volumes/Test'
  exit 0
fi
exit 0
STUB
  chmod +x "$STUB_DIR/anylinuxfs"

  run "$SCRIPT" --fs-driver ntfs-3g disk2s1
  [ "$status" -eq 0 ]
  run cat "$attempts_file"
  [ "$output" -eq 2 ]
}


