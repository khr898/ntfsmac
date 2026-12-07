#!/usr/bin/env bats
# Read-only per-session security status (T06): stored state is re-verified live and may only be
# downgraded, never upgraded. Every external binary is a logging fake.

setup() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  SCRIPT="$REPO_ROOT/cli/lib/security-status.sh"
  STUB_DIR="$(mktemp -d)"
  export NTFSMAC_SECURITY_STATE_DIR="$STUB_DIR/state"
  export NTFSMAC_PFCTL_BIN="$STUB_DIR/pfctl"
  export NTFSMAC_ROUTE_BIN="$STUB_DIR/route"
  export NTFSMAC_SECURITY_MOUNT_OUTPUT="disk2s1.local:/mnt/Test on /Volumes/Test (nfs, nodev, nosuid)"
  export NTFSMAC_SECURITY_RESOLVED_IP_OVERRIDE="172.27.1.2"
  unset NTFSMAC_ROUTE_GUARD_INTERFACE_OVERRIDE
  export PFCTL_LOG="$STUB_DIR/pfctl.calls"
  export ROUTE_LOG="$STUB_DIR/route.calls"
  export FAKE_ROUTE_IFACE="bridge100"
  export FAKE_PF_ENABLED="1"
  export FAKE_ANCHOR_RULES="1"
  mkdir -p "$NTFSMAC_SECURITY_STATE_DIR"
  chmod 700 "$NTFSMAC_SECURITY_STATE_DIR"

  cat > "$NTFSMAC_PFCTL_BIN" <<'STUB'
#!/bin/bash
echo "$@" >> "$PFCTL_LOG"
if [[ "$*" == "-s info" ]]; then
  if [[ "$FAKE_PF_ENABLED" == "1" ]]; then
    echo 'Status: Enabled for 0 days 00:10:00           Debug: Urgent'
  else
    echo 'Status: Disabled for 0 days 00:10:00          Debug: Urgent'
  fi
elif [[ "$1" == "-a" && "$3" == "-sr" ]]; then
  if [[ "$FAKE_ANCHOR_RULES" == "1" ]]; then
    session="${2##*-}"
    echo "pass out quick label ntfsmac-${session}-nfs"
  fi
fi
exit 0
STUB
  cat > "$NTFSMAC_ROUTE_BIN" <<'STUB'
#!/bin/bash
echo "$@" >> "$ROUTE_LOG"
if [[ "$1" == "-n" && "$2" == "get" ]]; then
  echo "   route to: $3"
  echo "  interface: $FAKE_ROUTE_IFACE"
fi
exit 0
STUB
  chmod +x "$NTFSMAC_PFCTL_BIN" "$NTFSMAC_ROUTE_BIN"
}

teardown() {
  rm -rf "$STUB_DIR"
}

# write_state <session> <private_link> <vpn_route> <pf_policy> [route_owned]
write_state() {
  local session="$1" private="$2" route="$3" pf="$4" owned="${5:-0}"
  {
    printf 'schema=1\nsession=%s\nendpoint=172.27.1.2\nsubnet=172.27.1.0/30\n' "$session"
    printf 'interface=bridge100\nanchor=com.apple/ntfsmac-%s\npf_token=A1B2C3D4\n' "$session"
    printf 'route_owned=%s\n' "$owned"
    printf 'private_link=%s\nprivate_reason=PRIVATE_VMNET_SOFT\n' "$private"
    printf 'vpn_route=%s\nvpn_route_reason=ROUTE_ALREADY_PRIVATE\n' "$route"
    printf 'pf_policy=%s\npf_reason=PF_EVALUATED\n' "$pf"
    printf 'overall=enforced\noverall_reason=SECURITY_ENFORCED\n'
  } > "$NTFSMAC_SECURITY_STATE_DIR/$session.state"
  chmod 600 "$NTFSMAC_SECURITY_STATE_DIR/$session.state"
}

@test "stored enforced state that still holds live prints the 4-line contract" {
  write_state disk2s1 enforced notRequired enforced
  run "$SCRIPT" disk2s1
  [ "$status" -eq 0 ]
  [ "${#lines[@]}" -eq 4 ]
  [ "${lines[0]}" = "security_private_link=enforced reason=PRIVATE_VMNET_SOFT" ]
  [ "${lines[1]}" = "security_vpn_route=notRequired reason=ROUTE_ALREADY_PRIVATE" ]
  [ "${lines[2]}" = "security_pf_policy=enforced reason=PF_EVALUATED" ]
  [ "${lines[3]}" = "security_overall=enforced reason=SECURITY_ENFORCED" ]
}

@test "an emptied PF anchor downgrades pf_policy to PF_ANCHOR_MISSING" {
  write_state disk2s1 enforced notRequired enforced
  export FAKE_ANCHOR_RULES="0"
  run "$SCRIPT" disk2s1
  [ "$status" -eq 0 ]
  [ "${lines[2]}" = "security_pf_policy=notEnforced reason=PF_ANCHOR_MISSING" ]
  [ "${lines[3]}" = "security_overall=notEnforced reason=SECURITY_INCOMPLETE" ]
}

@test "disabled PF downgrades pf_policy to PF_DISABLED" {
  write_state disk2s1 enforced notRequired enforced
  export FAKE_PF_ENABLED="0"
  run "$SCRIPT" disk2s1
  [ "$status" -eq 0 ]
  [ "${lines[2]}" = "security_pf_policy=notEnforced reason=PF_DISABLED" ]
}

@test "a VPN that captured the route after mount downgrades notRequired" {
  write_state disk2s1 enforced notRequired enforced
  export FAKE_ROUTE_IFACE="utun4"
  run "$SCRIPT" disk2s1
  [ "$status" -eq 0 ]
  [ "${lines[1]}" = "security_vpn_route=notEnforced reason=VPN_CAPTURED_AFTER_MOUNT" ]
  [ "${lines[3]}" = "security_overall=notEnforced reason=SECURITY_INCOMPLETE" ]
}

@test "an owned route that no longer resolves via the bridge is ROUTE_DRIFTED" {
  write_state disk2s1 enforced enforced enforced 1
  export FAKE_ROUTE_IFACE="utun4"
  run "$SCRIPT" disk2s1
  [ "$status" -eq 0 ]
  [ "${lines[1]}" = "security_vpn_route=notEnforced reason=ROUTE_DRIFTED" ]
}

@test "an owned route still on the bridge stays enforced" {
  write_state disk2s1 enforced enforced enforced 1
  run "$SCRIPT" disk2s1
  [ "$status" -eq 0 ]
  [ "${lines[1]}" = "security_vpn_route=enforced reason=ROUTE_ALREADY_PRIVATE" ]
}

@test "a private link whose NFS mount is gone becomes MOUNT_NOT_OBSERVED" {
  write_state disk2s1 enforced notRequired enforced
  export NTFSMAC_SECURITY_MOUNT_OUTPUT=""
  run "$SCRIPT" disk2s1
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "security_private_link=unknown reason=MOUNT_NOT_OBSERVED" ]
  [ "${lines[3]}" = "security_overall=unknown reason=PRIVATE_LINK_UNRESOLVED" ]
}

@test "stored notEnforced is never upgraded even when live checks pass" {
  write_state disk2s1 notEnforced notEnforced notEnforced
  run "$SCRIPT" disk2s1
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "security_private_link=notEnforced reason=PRIVATE_VMNET_SOFT" ]
  [ "${lines[1]}" = "security_vpn_route=notEnforced reason=ROUTE_ALREADY_PRIVATE" ]
  [ "${lines[2]}" = "security_pf_policy=notEnforced reason=PF_EVALUATED" ]
  [ "${lines[3]}" = "security_overall=notEnforced reason=SECURITY_INCOMPLETE" ]
}

@test "Private Relay notRequired PF is reported as stored without PF probes" {
  write_state disk2s1 enforced notRequired notRequired
  run "$SCRIPT" disk2s1
  [ "$status" -eq 0 ]
  [ "${lines[2]}" = "security_pf_policy=notRequired reason=PF_EVALUATED" ]
  [ ! -f "$PFCTL_LOG" ]
}

@test "garbage stored tokens are reported as unknown" {
  write_state disk2s1 enforced notRequired enforced
  sed -i '' 's/^pf_policy=.*/pf_policy=enforced;rm/; s/^pf_reason=.*/pf_reason=x y/' \
    "$NTFSMAC_SECURITY_STATE_DIR/disk2s1.state"
  run "$SCRIPT" disk2s1
  [ "$status" -eq 0 ]
  [ "${lines[2]}" = "security_pf_policy=unknown reason=STATE_INVALID" ]
}

@test "a tampered anchor is never passed to pfctl" {
  write_state disk2s1 enforced notRequired enforced
  sed -i '' 's#^anchor=.*#anchor=com.apple/ntfsmac-disk9s9#' "$NTFSMAC_SECURITY_STATE_DIR/disk2s1.state"
  run "$SCRIPT" disk2s1
  [ "$status" -eq 0 ]
  [ "${lines[2]}" = "security_pf_policy=unknown reason=STATE_INVALID" ]
  run grep -F 'disk9s9' "$PFCTL_LOG"
  [ "$status" -ne 0 ]
}

@test "no state for the session exits 3" {
  run "$SCRIPT" disk2s1
  [ "$status" -eq 3 ]
  [ -z "$output" ]
}

@test "an invalid device argument exits 1 and runs nothing" {
  write_state disk2s1 enforced notRequired enforced
  run "$SCRIPT" 'disk1;rm'
  [ "$status" -eq 1 ]
  [ ! -f "$PFCTL_LOG" ]
  [ ! -f "$ROUTE_LOG" ]
}

@test "a symlinked state file is reported unknown, not followed" {
  mkdir -p "$STUB_DIR/elsewhere"
  write_state disk2s1 enforced notRequired enforced
  mv "$NTFSMAC_SECURITY_STATE_DIR/disk2s1.state" "$STUB_DIR/elsewhere/disk2s1.state"
  ln -s "$STUB_DIR/elsewhere/disk2s1.state" "$NTFSMAC_SECURITY_STATE_DIR/disk2s1.state"
  run "$SCRIPT" disk2s1
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "security_private_link=unknown reason=STATE_ENTRY_UNSAFE" ]
  [ "${lines[3]}" = "security_overall=unknown reason=STATE_ENTRY_UNSAFE" ]
  [ ! -f "$PFCTL_LOG" ]
}

@test "a symlinked state directory is refused" {
  mv "$NTFSMAC_SECURITY_STATE_DIR" "$STUB_DIR/real-state"
  ln -s "$STUB_DIR/real-state" "$NTFSMAC_SECURITY_STATE_DIR"
  write_state disk2s1 enforced notRequired enforced
  run "$SCRIPT" disk2s1
  [ "$status" -eq 1 ]
  [[ "$output" != *"enforced"* ]] || false
}

@test "no argument prints one block per session" {
  write_state disk2s1 enforced notRequired enforced
  write_state disk3 notEnforced notEnforced notEnforced
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "${#lines[@]}" -eq 10 ]
  [ "${lines[0]}" = "session=disk2s1" ]
  [ "${lines[5]}" = "session=disk3" ]
  [ "${lines[9]}" = "security_overall=notEnforced reason=SECURITY_INCOMPLETE" ]
}

@test "no argument and no sessions exits 3" {
  run "$SCRIPT"
  [ "$status" -eq 3 ]
}

@test "output never leaks addresses, interfaces or anchors" {
  write_state disk2s1 enforced enforced enforced 1
  export FAKE_ROUTE_IFACE="utun4"
  run "$SCRIPT" disk2s1
  [[ "$output" != *"172."* ]] || false
  [[ "$output" != *"bridge"* ]] || false
  [[ "$output" != *"utun"* ]] || false
  [[ "$output" != *"com.apple"* ]] || false
  [[ "$output" != *"A1B2C3D4"* ]] || false
}

@test "status never invokes a mutating pfctl or route command" {
  write_state disk2s1 enforced enforced enforced 1
  write_state disk3 enforced notRequired enforced
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  run grep -E -- '(^| )-(E|X|F|f|e|d)( |$)' "$PFCTL_LOG"
  [ "$status" -ne 0 ]
  run grep -E -- '^(add|delete|change|flush)' "$ROUTE_LOG"
  [ "$status" -ne 0 ]
}

@test "status does not write to the state directory" {
  write_state disk2s1 enforced notRequired enforced
  before="$(ls -lA "$NTFSMAC_SECURITY_STATE_DIR"; cat "$NTFSMAC_SECURITY_STATE_DIR/disk2s1.state")"
  export FAKE_ANCHOR_RULES="0"
  run "$SCRIPT" disk2s1
  after="$(ls -lA "$NTFSMAC_SECURITY_STATE_DIR"; cat "$NTFSMAC_SECURITY_STATE_DIR/disk2s1.state")"
  [ "$before" = "$after" ]
}
