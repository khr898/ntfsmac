#!/usr/bin/env bats
# tests/cli/resolve-vendor-bin.bats — tests for vendor binary resolution security hardening.

setup() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  SCRIPT="$REPO_ROOT/cli/lib/resolve-vendor-bin.sh"
}

@test "resolve_vendor_bin skips PATH when EUID is 0" {
  local temp_dir
  temp_dir="$(mktemp -d)"

  mkdir -p "$temp_dir/fake-bin" "$temp_dir/secure-prefix/bin"
  cat <<'EOF' > "$temp_dir/fake-bin/anylinuxfs"
#!/bin/sh
echo "untrusted-path"
EOF
  chmod +x "$temp_dir/fake-bin/anylinuxfs"

  cat <<'EOF' > "$temp_dir/secure-prefix/bin/anylinuxfs"
#!/bin/sh
echo "secure-prefix"
EOF
  chmod +x "$temp_dir/secure-prefix/bin/anylinuxfs"

  # Under simulated EUID=0, even when fake-bin is first on PATH, PATH lookup is skipped
  run bash -c "
    export PATH=\"$temp_dir/fake-bin:\$PATH\"
    export NTFSMAC_PREFIX=\"$temp_dir/secure-prefix\"
    export NTFSMAC_EFFECTIVE_UID=0
    source \"$SCRIPT\"
    resolve_vendor_bin anylinuxfs
  "
  rm -rf "$temp_dir"
  [ "$status" -eq 0 ]
  [ "$output" = "$temp_dir/secure-prefix/bin/anylinuxfs" ]
}

@test "resolve_vendor_bin uses PATH when EUID is non-zero" {
  local temp_dir
  temp_dir="$(mktemp -d)"

  mkdir -p "$temp_dir/fake-bin" "$temp_dir/secure-prefix/bin"
  cat <<'EOF' > "$temp_dir/fake-bin/anylinuxfs"
#!/bin/sh
echo "untrusted-path"
EOF
  chmod +x "$temp_dir/fake-bin/anylinuxfs"

  cat <<'EOF' > "$temp_dir/secure-prefix/bin/anylinuxfs"
#!/bin/sh
echo "secure-prefix"
EOF
  chmod +x "$temp_dir/secure-prefix/bin/anylinuxfs"

  # Under simulated EUID=1000, PATH is used
  run bash -c "
    export PATH=\"$temp_dir/fake-bin:\$PATH\"
    export NTFSMAC_PREFIX=\"$temp_dir/secure-prefix\"
    export NTFSMAC_EFFECTIVE_UID=1000
    source \"$SCRIPT\"
    resolve_vendor_bin anylinuxfs
  "
  rm -rf "$temp_dir"
  [ "$status" -eq 0 ]
  [ "$output" = "$temp_dir/fake-bin/anylinuxfs" ]
}

@test "resolve_vendor_bin honors NTFSMAC_ALLOW_UNSAFE_PATH=1 for test harnesses even when EUID is 0" {
  local temp_dir
  temp_dir="$(mktemp -d)"

  mkdir -p "$temp_dir/fake-bin" "$temp_dir/secure-prefix/bin"
  cat <<'EOF' > "$temp_dir/fake-bin/anylinuxfs"
#!/bin/sh
echo "untrusted-path"
EOF
  chmod +x "$temp_dir/fake-bin/anylinuxfs"

  cat <<'EOF' > "$temp_dir/secure-prefix/bin/anylinuxfs"
#!/bin/sh
echo "secure-prefix"
EOF
  chmod +x "$temp_dir/secure-prefix/bin/anylinuxfs"

  run bash -c "
    export PATH=\"$temp_dir/fake-bin:\$PATH\"
    export NTFSMAC_PREFIX=\"$temp_dir/secure-prefix\"
    export NTFSMAC_ALLOW_UNSAFE_PATH=1
    export NTFSMAC_EFFECTIVE_UID=0
    source \"$SCRIPT\"
    resolve_vendor_bin anylinuxfs
  "
  rm -rf "$temp_dir"
  [ "$status" -eq 0 ]
  [ "$output" = "$temp_dir/fake-bin/anylinuxfs" ]
}

@test "resolve_vendor_bin ignores homebrew candidate when EUID is 0" {
  local temp_dir
  temp_dir="$(mktemp -d)"

  # Only homebrew prefix has the binary, NTFSMAC_PREFIX does not
  mkdir -p "$temp_dir/homebrew/opt/ntfsmac/bin" "$temp_dir/empty-prefix"
  cat <<'EOF' > "$temp_dir/homebrew/opt/ntfsmac/bin/anylinuxfs"
#!/bin/sh
echo "homebrew"
EOF
  chmod +x "$temp_dir/homebrew/opt/ntfsmac/bin/anylinuxfs"

  run bash -c "
    export PATH=\"/usr/bin:/bin\"
    export NTFSMAC_PREFIX=\"$temp_dir/empty-prefix\"
    export NTFSMAC_EFFECTIVE_UID=0
    source \"$SCRIPT\"
    RESOLVE_VENDOR_BIN_HOMEBREW_OPT_PREFIX=\"$temp_dir/homebrew/opt/ntfsmac\"
    resolve_vendor_bin anylinuxfs
  "
  rm -rf "$temp_dir"
  # Should fail to resolve because Homebrew prefix is ignored under EUID=0
  [ "$status" -ne 0 ]
}

# --- Issue #30: root mode trusts the install tree the resolver itself is running from --------
# `mount.sh` re-execs itself under sudo from the Homebrew Cellar tree; sudo drops NTFSMAC_PREFIX,
# so the old root-mode search (only /usr/local/ntfsmac) never found the Cellar's anylinuxfs.

# make_install_tree <root> — lays out a Formula/install.sh-shaped tree with the real resolver
# copied into libexec/ntfsmac/lib, exactly where both installers put it.
make_install_tree() {
  local root="$1"
  mkdir -p "$root/bin" "$root/libexec/ntfsmac/lib"
  cp "$SCRIPT" "$root/libexec/ntfsmac/lib/resolve-vendor-bin.sh"
  printf '#!/bin/sh\necho self-tree\n' > "$root/bin/anylinuxfs"
  printf '#!/bin/sh\n' > "$root/libexec/vmproxy"
  chmod +x "$root/bin/anylinuxfs" "$root/libexec/vmproxy"
}

@test "root mode finds anylinuxfs in the Cellar tree the resolver is sourced from" {
  local temp_dir tree
  temp_dir="$(cd -P "$(mktemp -d)" && pwd)"
  tree="$temp_dir/Cellar/ntfsmac/1.0"
  make_install_tree "$tree"
  mkdir -p "$temp_dir/empty-prefix"

  run env -i PATH=/usr/bin:/bin bash -c "
    export NTFSMAC_PREFIX=\"$temp_dir/empty-prefix\"
    export NTFSMAC_EFFECTIVE_UID=0
    source \"$tree/libexec/ntfsmac/lib/resolve-vendor-bin.sh\"
    resolve_vendor_bin anylinuxfs && resolve_vendor_bin vmproxy
  "
  rm -rf "$temp_dir"
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "$tree/bin/anylinuxfs" ]
  [ "${lines[1]}" = "$tree/libexec/vmproxy" ]
}

@test "root mode resolves the self tree through a symlinked opt/ path (realpath'd)" {
  local temp_dir tree
  temp_dir="$(cd -P "$(mktemp -d)" && pwd)"
  tree="$temp_dir/Cellar/ntfsmac/1.0"
  make_install_tree "$tree"
  mkdir -p "$temp_dir/opt"
  ln -s "$tree" "$temp_dir/opt/ntfsmac"

  run env -i PATH=/usr/bin:/bin bash -c "
    export NTFSMAC_PREFIX=\"$temp_dir/nowhere\"
    export NTFSMAC_EFFECTIVE_UID=0
    source \"$temp_dir/opt/ntfsmac/libexec/ntfsmac/lib/resolve-vendor-bin.sh\"
    resolve_vendor_bin anylinuxfs
  "
  rm -rf "$temp_dir"
  [ "$status" -eq 0 ]
  [ "$output" = "$tree/bin/anylinuxfs" ]
}

@test "root mode still ignores PATH even when sourced from an install tree" {
  local temp_dir tree
  temp_dir="$(cd -P "$(mktemp -d)" && pwd)"
  tree="$temp_dir/Cellar/ntfsmac/1.0"
  make_install_tree "$tree"
  rm "$tree/bin/anylinuxfs"
  mkdir -p "$temp_dir/fake-bin"
  printf '#!/bin/sh\n' > "$temp_dir/fake-bin/anylinuxfs"
  chmod +x "$temp_dir/fake-bin/anylinuxfs"

  run env -i PATH="$temp_dir/fake-bin:/usr/bin:/bin" bash -c "
    export NTFSMAC_PREFIX=\"$temp_dir/nowhere\"
    export NTFSMAC_EFFECTIVE_UID=0
    source \"$tree/libexec/ntfsmac/lib/resolve-vendor-bin.sh\"
    resolve_vendor_bin anylinuxfs
  "
  rm -rf "$temp_dir"
  [ "$status" -ne 0 ]
  [ -z "$output" ]
}

@test "root mode still ignores the homebrew opt prefix when it isn't the self tree" {
  local temp_dir tree
  temp_dir="$(cd -P "$(mktemp -d)" && pwd)"
  tree="$temp_dir/Cellar/ntfsmac/1.0"
  make_install_tree "$tree"
  rm "$tree/bin/anylinuxfs"
  mkdir -p "$temp_dir/homebrew/opt/ntfsmac/bin"
  printf '#!/bin/sh\n' > "$temp_dir/homebrew/opt/ntfsmac/bin/anylinuxfs"
  chmod +x "$temp_dir/homebrew/opt/ntfsmac/bin/anylinuxfs"

  run env -i PATH=/usr/bin:/bin bash -c "
    export NTFSMAC_PREFIX=\"$temp_dir/nowhere\"
    export NTFSMAC_EFFECTIVE_UID=0
    source \"$tree/libexec/ntfsmac/lib/resolve-vendor-bin.sh\"
    RESOLVE_VENDOR_BIN_HOMEBREW_OPT_PREFIX=\"$temp_dir/homebrew/opt/ntfsmac\"
    resolve_vendor_bin anylinuxfs
  "
  rm -rf "$temp_dir"
  [ "$status" -ne 0 ]
}

@test "self prefix is empty when sourced from the repo's cli/lib" {
  run bash -c "source \"$SCRIPT\"; printf '[%s]' \"\$RESOLVE_VENDOR_BIN_SELF_PREFIX\""
  [ "$status" -eq 0 ]
  [ "$output" = "[]" ]
}

@test "NTFSMAC_RESOLVER_SELF_PREFIX is ignored unless NTFSMAC_ALLOW_UNSAFE_PATH=1" {
  local temp_dir
  temp_dir="$(cd -P "$(mktemp -d)" && pwd)"
  mkdir -p "$temp_dir/evil/bin" "$temp_dir/nowhere"
  printf '#!/bin/sh\n' > "$temp_dir/evil/bin/anylinuxfs"
  chmod +x "$temp_dir/evil/bin/anylinuxfs"

  run env -i PATH=/usr/bin:/bin bash -c "
    export NTFSMAC_PREFIX=\"$temp_dir/nowhere\"
    export NTFSMAC_EFFECTIVE_UID=0
    export NTFSMAC_RESOLVER_SELF_PREFIX=\"$temp_dir/evil\"
    source \"$SCRIPT\"
    resolve_vendor_bin anylinuxfs
  "
  [ "$status" -ne 0 ]

  run env -i PATH=/usr/bin:/bin bash -c "
    export NTFSMAC_PREFIX=\"$temp_dir/nowhere\"
    export NTFSMAC_EFFECTIVE_UID=0
    export NTFSMAC_ALLOW_UNSAFE_PATH=1
    export NTFSMAC_RESOLVER_SELF_PREFIX=\"$temp_dir/evil\"
    source \"$SCRIPT\"
    RESOLVE_VENDOR_BIN_HOMEBREW_OPT_PREFIX=\"$temp_dir/nowhere\"
    resolve_vendor_bin anylinuxfs
  "
  rm -rf "$temp_dir"
  [ "$status" -eq 0 ]
  [ "$output" = "$temp_dir/evil/bin/anylinuxfs" ]
}

@test "resolve_vendor_bin_searched_prefixes lists the root-mode prefixes, de-duplicated" {
  local temp_dir tree
  temp_dir="$(cd -P "$(mktemp -d)" && pwd)"
  tree="$temp_dir/Cellar/ntfsmac/1.0"
  make_install_tree "$tree"

  run env -i PATH=/usr/bin:/bin bash -c "
    export NTFSMAC_PREFIX=\"/usr/local/ntfsmac\"
    export NTFSMAC_EFFECTIVE_UID=0
    source \"$tree/libexec/ntfsmac/lib/resolve-vendor-bin.sh\"
    resolve_vendor_bin_searched_prefixes
  "
  [ "$status" -eq 0 ]
  [ "$output" = "/usr/local/ntfsmac, $tree" ]

  run env -i PATH=/usr/bin:/bin bash -c "
    export NTFSMAC_PREFIX=\"$tree\"
    export NTFSMAC_EFFECTIVE_UID=0
    source \"$tree/libexec/ntfsmac/lib/resolve-vendor-bin.sh\"
    resolve_vendor_bin_searched_prefixes
  "
  rm -rf "$temp_dir"
  [ "$output" = "$tree" ]
}

# D8: a GUI runtime tree and a CLI install can sit side by side; each uses its own binaries.
@test "without NTFSMAC_PREFIX the resolver's own tree comes before the default CLI prefix" {
  local temp_dir tree
  temp_dir="$(cd -P "$(mktemp -d)" && pwd)"
  tree="$temp_dir/gui runtime"
  make_install_tree "$tree"
  run env -i PATH=/usr/bin:/bin bash -c "
    export NTFSMAC_EFFECTIVE_UID=0
    source \"$tree/libexec/ntfsmac/lib/resolve-vendor-bin.sh\"
    resolve_vendor_bin_prefix_list | head -1
  "
  rm -rf "$temp_dir"
  [ "$status" -eq 0 ]
  [ "$output" = "$tree" ]
}
