#!/usr/bin/env bats
# tests/build/guest-prune.bats — the first-boot guest prune removes only unreachable files, keeps
# every binary the guest runs, rolls back on any failed load check, and embeds cleanly into the Go
# vm-setup.sh template.

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  PRUNE="$REPO_ROOT/build/lib/guest-prune.sh"
  ROOT="$(mktemp -d)"
  TOOLS="$(mktemp -d)"
  # Fake loader check: a file "loads" when it exists and does not contain "BROKEN".
  printf '#!/bin/sh\n[ -e "$1" ] && ! grep -q BROKEN "$1"\n' > "$TOOLS/check"
  chmod +x "$TOOLS/check"
}

teardown() {
  rm -rf "$ROOT" "$TOOLS"
  if [ -n "${WORK:-}" ]; then rm -rf "$WORK"; fi
}

keep_paths() {
  sh -c '. "$1"; for p in $NTFSMAC_PRUNE_KEEP; do echo "$p"; done' _ "$PRUNE"
}

# A representative guest tree: every kept binary plus one real file per prune category.
make_guest_tree() {
  local path
  while IFS= read -r path; do
    mkdir -p "$ROOT$(dirname "$path")"
    printf 'keep %s\n' "$path" > "$ROOT$path"
  done < <(keep_paths)
  for path in \
    /usr/lib/python3.12/os.py /usr/lib/libpython3.12.so.1.0 /usr/bin/python3.12 \
    /usr/sbin/mountstats /usr/lib/libstdc++.so.6.0.34 /usr/lib/libsqlite3.so.3.53.4 \
    /usr/sbin/rpc.gssd /usr/sbin/rpc.idmapd /sbin/nfsdcltrack /sbin/mount.nfs /usr/lib/libevent-2.1.so.7 \
    /usr/lib/libkdb5.so.10.0 /usr/lib/krb5/plugins/kdb/db2.so /usr/lib/liblvm2cmd.so.2.03 \
    /usr/lib/device-mapper/libdevmapper-event-lvm2thin.so /sbin/integritysetup /usr/lib/bash/stat \
    /usr/bin/unsquashfs /usr/bin/mksquashfs /usr/lib/libzstd.so.1.5.7 /lib/modules/6.12.62/fs/zfs/zfs.ko \
    /usr/lib/engines-3/afalg.so /bin/lowntfs-3g /usr/bin/scanelf /sbin/apk /usr/lib/libssl.so.3 \
    /usr/share/apk/keys/aarch64/k.rsa.pub /etc/ssl/certs/ca-certificates.crt; do
    mkdir -p "$ROOT$(dirname "$path")"
    printf 'prune %s\n' "$path" > "$ROOT$path"
  done
  ln -s python3.12 "$ROOT/usr/bin/python3"
  ln -s /bin/lowntfs-3g "$ROOT/sbin/mount.lowntfs-3g"
  # Files the prune must leave alone even though they sit next to pruned ones.
  mkdir -p "$ROOT/lib/modules/6.12.62" "$ROOT/usr/lib/ossl-modules"
  printf 'builtin\n' > "$ROOT/lib/modules/6.12.62/modules.builtin"
  printf 'lib\n' > "$ROOT/usr/lib/libcrypto.so.3"
  printf 'lib\n' > "$ROOT/usr/lib/libtirpc.so.3.0.0"
  printf 'lib\n' > "$ROOT/usr/lib/libgssapi_krb5.so.2.2"
  printf 'lib\n' > "$ROOT/usr/lib/libz.so.1.3.2"
  printf 'lib\n' > "$ROOT/usr/lib/libncursesw.so.6.5"
  printf 'lib\n' > "$ROOT/usr/lib/libreadline.so.8.3"
  printf 'lib\n' > "$ROOT/usr/lib/libdevmapper-event.so.1.02"
  mkdir -p "$ROOT/etc/ssl" "$ROOT/lib/apk/db" "$ROOT/etc/apk"
  printf 'conf\n' > "$ROOT/etc/ssl/openssl.cnf"
  printf 'P:ntfs-3g\n' > "$ROOT/lib/apk/db/installed"
  printf 'bash\n' > "$ROOT/etc/apk/world"
}

run_prune() {
  run env NTFSMAC_PRUNE_ROOT="$ROOT" NTFSMAC_PRUNE_CHECK="$TOOLS/check" NTFSMAC_GUEST_PRUNE="${1:-1}" \
    sh -c '. "$1"; ntfsmac_prune' _ "$PRUNE"
}

snapshot() {
  (cd "$ROOT" && find . \( -type f -o -type l \) -print | LC_ALL=C sort | while IFS= read -r f; do
    if [ -L "$f" ]; then printf '%s -> %s\n' "$f" "$(readlink "$f")"; else printf '%s %s\n' "$f" "$(cksum < "$f")"; fi
  done)
}

@test "prunes every unreachable category and keeps every binary the guest runs" {
  make_guest_tree
  run_prune 1
  [ "$status" -eq 0 ]
  [[ "$output" == *"ntfsmac-prune: removed "* ]] || false
  [ -z "$(cd "$ROOT" && find . -type f -name '*' -exec grep -l '^prune ' {} +)" ]
  [ ! -e "$ROOT/usr/bin/python3" ] && [ ! -L "$ROOT/usr/bin/python3" ]
  [ ! -L "$ROOT/sbin/mount.lowntfs-3g" ]
  [ ! -d "$ROOT/usr/lib/python3.12" ] && [ ! -d "$ROOT/lib/modules/6.12.62/fs/zfs" ]
  local path
  while IFS= read -r path; do
    [ -f "$ROOT$path" ] || { echo "kept binary removed: $path"; false; }
  done < <(keep_paths)
  for path in /lib/modules/6.12.62/modules.builtin /usr/lib/libcrypto.so.3 /usr/lib/libtirpc.so.3.0.0 \
              /usr/lib/libgssapi_krb5.so.2.2 /usr/lib/libz.so.1.3.2 /usr/lib/libncursesw.so.6.5 \
              /usr/lib/libreadline.so.8.3 /usr/lib/libdevmapper-event.so.1.02 /etc/ssl/openssl.cnf \
              /lib/apk/db/installed /etc/apk/world; do
    [ -f "$ROOT$path" ] || { echo "shared library removed: $path"; false; }
  done
  [ ! -e "$ROOT/.ntfsmac-prune" ]
}

@test "a failed load check restores every staged path byte-for-byte" {
  make_guest_tree
  local before
  printf 'BROKEN\n' >> "$ROOT/usr/sbin/rpc.mountd"
  before="$(snapshot)"
  run_prune 1
  [ "$status" -eq 0 ]
  [[ "$output" == *"check failed for: /usr/sbin/rpc.mountd"* ]] || false
  [[ "$output" == *"restoring every staged path"* ]] || false
  [ "$(snapshot)" = "$before" ]
  [ ! -e "$ROOT/.ntfsmac-prune" ]
}

@test "a missing kept binary also triggers the restore" {
  make_guest_tree
  rm "$ROOT/sbin/rpc.statd"
  local before
  before="$(snapshot)"
  run_prune 1
  [[ "$output" == *"check failed for: /sbin/rpc.statd"* ]] || false
  [ "$(snapshot)" = "$before" ]
}

@test "custom packages or a setup script skip the prune entirely" {
  make_guest_tree
  local before
  before="$(snapshot)"
  run_prune 0
  [ "$status" -eq 0 ]
  [[ "$output" == *"skipped (custom packages or a setup script are configured)"* ]] || false
  [ "$(snapshot)" = "$before" ]
}

@test "no prune pattern can match a kept binary" {
  run sh -c '. "$1"; set -f
    for keep in $NTFSMAC_PRUNE_KEEP; do
      for pattern in $NTFSMAC_PRUNE_PATHS; do
        case "$keep" in $pattern|$pattern/*) echo "$pattern matches $keep"; exit 1 ;; esac
      done
    done' _ "$PRUNE"
  [ "$status" -eq 0 ]
}

@test "the prune file can be embedded in a Go raw string" {
  run grep -c '`' "$PRUNE"
  [ "$output" = "0" ]
}

# Renders the patched Go template the way fmt.Sprintf would, then checks the generated vm-setup.sh.
render_vm_setup() {
  local src="${NTFSMAC_TEST_ANYLINUXFS_SRC:-$REPO_ROOT/vendor/src/anylinuxfs}"
  [ -f "$src/init-rootfs/main.go" ] || skip "anylinuxfs submodule not checked out"
  WORK="$(mktemp -d)"
  cp "$src/init-rootfs/main.go" "$WORK/main.go"
  bash -c 'source "$1/build/lib/lock.sh"; source "$1/cli/lib/runtime-alpine.sh"; source "$1/build/lib/patch-runtime-alpine.sh"
           runtime_alpine_load && patch_init_rootfs_runtime_alpine "$2"' _ "$REPO_ROOT" "$WORK" >/dev/null
  python3 - "$WORK/main.go" "$1" > "$WORK/vm-setup.sh" <<'PYEOF'
import re, sys
text = open(sys.argv[1]).read()
m = re.search(r'vmSetupScriptContent := fmt\.Sprintf\(`(.*?)`, ([^)]*)\)', text, re.S)
fmt, args = m.group(1), [a.strip() for a in m.group(2).split(",")]
values = {"proxyExport": "", "setupScript": "", "packagesStr": "bash", "ntfsmacGuestPrune": sys.argv[2]}
verbs = re.findall(r'%[%sdq]', fmt)
assert len([v for v in verbs if v != "%%"]) == len(args), (verbs, args)
it = iter(args)
print(re.sub(r'%[%sdq]', lambda v: "%" if v.group(0) == "%%" else values[next(it)], fmt), end="")
PYEOF
}

@test "patched init-rootfs renders a syntactically valid vm-setup.sh that runs the prune last" {
  render_vm_setup 1
  run sh -n "$WORK/vm-setup.sh"
  [ "$status" -eq 0 ]
  [ "$(tail -n 1 "$WORK/vm-setup.sh")" = "ntfsmac_prune" ]
  [ "$(sed -n 3p "$WORK/vm-setup.sh")" = "export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" ]
  [ "$(sed -n 4p "$WORK/vm-setup.sh")" = "NTFSMAC_GUEST_PRUNE=1" ]
  grep -q 'customPackages) == 0 && strings.TrimSpace(setupScript) == ""' "$WORK/main.go"
  # Only the prune section is safe to execute on the host.
  { grep -x 'NTFSMAC_GUEST_PRUNE=1' "$WORK/vm-setup.sh"; sed -n '/^# shellcheck shell=sh$/,$p' "$WORK/vm-setup.sh"; } > "$WORK/prune-section.sh"
  make_guest_tree
  run env NTFSMAC_PRUNE_ROOT="$ROOT" NTFSMAC_PRUNE_CHECK="$TOOLS/check" sh "$WORK/prune-section.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"ntfsmac-prune: removed "* ]] || false
  [ ! -d "$ROOT/usr/lib/python3.12" ]
}

@test "the rendered script keeps the prune off when the Go guard says so" {
  render_vm_setup 0
  { grep -x 'NTFSMAC_GUEST_PRUNE=0' "$WORK/vm-setup.sh"; sed -n '/^# shellcheck shell=sh$/,$p' "$WORK/vm-setup.sh"; } > "$WORK/prune-section.sh"
  make_guest_tree
  run env NTFSMAC_PRUNE_ROOT="$ROOT" NTFSMAC_PRUNE_CHECK="$TOOLS/check" sh "$WORK/prune-section.sh"
  [[ "$output" == *"skipped"* ]] || false
  [ -d "$ROOT/usr/lib/python3.12" ]
}

@test "the download trim runs only for default packages and falls back to a plain install" {
  render_vm_setup 1
  local guard community virtual upgrade fallback
  guard="$(grep -n '^if \[ "$NTFSMAC_GUEST_PRUNE" = 1 \]; then$' "$WORK/vm-setup.sh" | head -n 1 | cut -d: -f1)"
  community="$(grep -nF "sed -i '/\\/community\$/d' /etc/apk/repositories" "$WORK/vm-setup.sh" | cut -d: -f1)"
  virtual="$(grep -nF 'apk --no-network --no-cache add --virtual python3 >/dev/null 2>&1 || true' "$WORK/vm-setup.sh" | cut -d: -f1)"
  upgrade="$(grep -nx 'apk --update --no-cache upgrade || exit 1' "$WORK/vm-setup.sh" | cut -d: -f1)"
  fallback="$(grep -nxF 'ntfsmac_add || { apk --no-network --no-cache del python3 >/dev/null 2>&1; ntfsmac_add; }' "$WORK/vm-setup.sh" | cut -d: -f1)"
  [ -n "$guard" ] && [ -n "$community" ] && [ -n "$virtual" ] && [ -n "$upgrade" ] && [ -n "$fallback" ]
  [ "$guard" -lt "$community" ] && [ "$community" -lt "$virtual" ] && [ "$virtual" -lt "$upgrade" ] && [ "$upgrade" -lt "$fallback" ]
}

@test "the community-repo filter removes only community lines" {
  printf '%s\n' https://dl-cdn.alpinelinux.org/alpine/v3.23/main https://dl-cdn.alpinelinux.org/alpine/v3.23/community > "$ROOT/repositories"
  sed '/\/community$/d' "$ROOT/repositories" > "$ROOT/out"
  [ "$(cat "$ROOT/out")" = "https://dl-cdn.alpinelinux.org/alpine/v3.23/main" ]
}
