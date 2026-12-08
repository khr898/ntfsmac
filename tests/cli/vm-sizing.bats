#!/usr/bin/env bats
# shellcheck disable=SC2034 # NTFSMAC_VM_DEFAULT_* are read by the sourced vm-sizing.sh functions
# T17: ntfsmac's default VM size is applied through `anylinuxfs config` only where it owns the
# value. A user's own [krun] values are never touched. The fake anylinuxfs logs its argv and
# writes the [krun] keys it was given, like the real `config` subcommand.

setup() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  STUB_DIR="$(mktemp -d "${BATS_TMPDIR:-${TMPDIR:-/tmp}}/vm-sizing.XXXXXX")"
  HOME_DIR="$STUB_DIR/home"
  PROFILE="$HOME_DIR/Library/Application Support/ntfsmac-cli"
  mkdir -p "$PROFILE"
  CONFIG="$PROFILE/config.toml"
  MARKER="$PROFILE/ntfsmac-vm-sizing"
  export CALLS="$STUB_DIR/calls"
  ANYLINUXFS="$STUB_DIR/anylinuxfs"
  cat > "$ANYLINUXFS" <<'STUB'
#!/bin/bash
echo "$*" >> "$CALLS"
[[ "$1" == "config" ]] || exit 1
shift
conf="$NTFSMAC_PROFILE_DIR/config.toml"
while (( $# )); do
  case "$1" in
    --num-vcpus) key=num_vcpus ;;
    --ram-size-mib) key=ram_size_mib ;;
  esac
  touch "$conf"
  if grep -q "^$key" "$conf"; then
    sed -i '' "s/^$key = .*/$key = $2/" "$conf"
  else
    grep -q '^\[krun\]' "$conf" || printf '[krun]\n' >> "$conf"
    sed -i '' "/^\[krun\]/a\\
$key = $2
" "$conf"
  fi
  shift 2
done
STUB
  chmod +x "$ANYLINUXFS"
  # shellcheck source=../../cli/lib/vm-sizing.sh
  source "$REPO_ROOT/cli/lib/vm-sizing.sh"
}

teardown() {
  rm -rf "$STUB_DIR"
}

@test "vm-sizing: decision table" {
  [ "$(vm_sizing_decide "" "" 2 1)" = "set" ]    # absent, default differs from upstream
  [ "$(vm_sizing_decide "" "" 1 1)" = "keep" ]   # absent already means the upstream value
  [ "$(vm_sizing_decide 4 "" 2 1)" = "keep" ]    # user's value, never ours
  [ "$(vm_sizing_decide 2 2 3 1)" = "set" ]      # ours, default moved
  [ "$(vm_sizing_decide 2 2 2 1)" = "keep" ]     # ours, already current
  [ "$(vm_sizing_decide 6 2 3 1)" = "keep" ]     # was ours, user changed it since
}

@test "vm-sizing: provisional defaults equal upstream, so a fresh home is left untouched" {
  run vm_sizing_apply "$PROFILE" "$ANYLINUXFS"
  [ "$status" -eq 0 ]
  [ ! -e "$CALLS" ]
  [ ! -e "$MARKER" ]
}

@test "vm-sizing: absent keys are set and recorded as ntfsmac's" {
  NTFSMAC_VM_DEFAULT_VCPUS=2 NTFSMAC_VM_DEFAULT_RAM_MIB=768
  run vm_sizing_apply "$PROFILE" "$ANYLINUXFS"
  [ "$status" -eq 0 ]
  [ "$(cat "$CALLS")" = "config --num-vcpus 2 --ram-size-mib 768" ]
  [ "$(cat "$MARKER")" = $'num_vcpus=2\nram_size_mib=768' ]
  grep -q '^num_vcpus = 2' "$CONFIG"
}

@test "vm-sizing: a user's own values are never touched" {
  printf '[network]\nproxy = "http://x"\n[krun]\nnum_vcpus = 4\nram_size_mib = 1024\n' > "$CONFIG"
  NTFSMAC_VM_DEFAULT_VCPUS=2 NTFSMAC_VM_DEFAULT_RAM_MIB=768
  run vm_sizing_apply "$PROFILE" "$ANYLINUXFS"
  [ "$status" -eq 0 ]
  [ ! -e "$CALLS" ]
  grep -q '^num_vcpus = 4' "$CONFIG"
}

@test "vm-sizing: values ntfsmac set itself move to a new default" {
  printf '[krun]\nnum_vcpus = 2\nram_size_mib = 768\n' > "$CONFIG"
  printf 'num_vcpus=2\nram_size_mib=768\n' > "$MARKER"
  NTFSMAC_VM_DEFAULT_VCPUS=3 NTFSMAC_VM_DEFAULT_RAM_MIB=768
  run vm_sizing_apply "$PROFILE" "$ANYLINUXFS"
  [ "$status" -eq 0 ]
  [ "$(cat "$CALLS")" = "config --num-vcpus 3" ]
  [ "$(cat "$MARKER")" = $'num_vcpus=3\nram_size_mib=768' ]
}

@test "vm-sizing: a value the user changed after ntfsmac set it stays the user's" {
  printf '[krun]\nnum_vcpus = 6\nram_size_mib = 768\n' > "$CONFIG"
  printf 'num_vcpus=2\nram_size_mib=768\n' > "$MARKER"
  NTFSMAC_VM_DEFAULT_VCPUS=3 NTFSMAC_VM_DEFAULT_RAM_MIB=768
  run vm_sizing_apply "$PROFILE" "$ANYLINUXFS"
  [ "$status" -eq 0 ]
  [ ! -e "$CALLS" ]
}

@test "vm-sizing: keys outside [krun] are not mistaken for VM settings" {
  printf '[other]\nnum_vcpus = 2\n' > "$CONFIG"
  printf 'num_vcpus=2\n' > "$MARKER"
  NTFSMAC_VM_DEFAULT_VCPUS=3
  run vm_sizing_apply "$PROFILE" "$ANYLINUXFS"
  [ "$status" -eq 0 ]
  [ "$(cat "$CALLS")" = "config --num-vcpus 3" ]
  [ "$(cat "$MARKER")" = "num_vcpus=3" ]
}

@test "vm-sizing: refuses when anything in the settings folder is a symlink" {
  ln -s /etc/hosts "$CONFIG"
  NTFSMAC_VM_DEFAULT_VCPUS=2
  run vm_sizing_apply "$PROFILE" "$ANYLINUXFS"
  [ "$status" -ne 0 ]
  [ ! -e "$CALLS" ]
}

@test "vm-sizing: rejects malformed defaults instead of passing them to anylinuxfs" {
  NTFSMAC_VM_DEFAULT_VCPUS="2 --log-level debug"
  run vm_sizing_apply "$PROFILE" "$ANYLINUXFS"
  [ "$status" -ne 0 ]
  [ ! -e "$CALLS" ]
}

@test "vm-sizing: the mount path applies sizing before starting the VM, best effort" {
  grep -q 'source "$NFS_MOUNT_LIB_DIR/vm-sizing.sh"' "$REPO_ROOT/cli/lib/nfs-mount.sh"
  grep -qF 'vm_sizing_apply "$(runtime_alpine_profile_dir "$runtime_home")" "$ANYLINUXFS_BIN" || true' "$REPO_ROOT/cli/lib/nfs-mount.sh"
}

@test "vm-sizing: describe reports upstream values for unset keys and the user's otherwise" {
  run vm_sizing_describe "$PROFILE"
  [ "$output" = "1 vCPU, 512 MiB" ]
  printf '[krun]\nnum_vcpus = 2\n' > "$CONFIG"
  run vm_sizing_describe "$PROFILE"
  [ "$output" = "2 vCPU, 512 MiB" ]
}
