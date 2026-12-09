#!/usr/bin/env bats
# D-S1: every release ships ntfsmac-guest-source-<ver>.tar next to the binaries, holding the Alpine
# aports build recipes and the upstream source files for every package in build/guest-manifest.txt.
# These tests use a fixture aports checkout and a fake curl; the real fetch is a [LIVE] release step.

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  SCRIPT="$REPO_ROOT/build/guest-source.sh"
  WORK="$(mktemp -d "${BATS_TMPDIR:-${TMPDIR:-/tmp}}/guest-source.XXXXXX")"
  APORTS="$WORK/aports"
  mkdir -p "$APORTS/main/bash" "$APORTS/community/ntfs-3g" "$WORK/bin"
  git -C "$APORTS" init -q
  cat > "$APORTS/main/bash/APKBUILD" <<'EOF'
pkgname=bash
pkgver=5.3.3
pkgrel=1
source="https://ftp.gnu.org/gnu/bash/bash-$pkgver.tar.gz
	fix.patch
	"
build() { make; }
EOF
  : > "$APORTS/main/bash/fix.patch"
  cat > "$APORTS/community/ntfs-3g/APKBUILD" <<'EOF'
pkgname=ntfs-3g
pkgver=2026.2.25
pkgrel=0
source="$pkgname-$pkgver.tgz::https://example.invalid/ntfs-3g/$pkgver.tgz"
EOF
  git -C "$APORTS" add -A
  git -C "$APORTS" -c user.name=t -c user.email=t@t commit -qm fixture
  cat > "$WORK/manifest.txt" <<'EOF'
# runtime: test
bash-5.3.3-r1 origin=bash
bash-doc-5.3.3-r1 origin=bash
ntfs-3g-2026.2.25-r0 origin=ntfs-3g
EOF
  # Fake curl: records the URL, writes the URL into the -o file.
  cat > "$WORK/bin/curl" <<EOF
#!/bin/bash
out=""; url=""
while [[ \$# -gt 0 ]]; do case "\$1" in -o) out="\$2"; shift 2 ;; -*) shift ;; *) url="\$1"; shift ;; esac; done
echo "\$url" >> "$WORK/curl.calls"
[[ "\$url" == *fail-me* ]] && exit 22
printf '%s' "\$url" > "\$out"
EOF
  chmod +x "$WORK/bin/curl"
  export PATH="$WORK/bin:$PATH"
}

teardown() {
  if [ -n "${WORK:-}" ]; then rm -rf "$WORK"; fi
}

run_source() {
  run "$SCRIPT" --manifest "$WORK/manifest.txt" --aports "$APORTS" --out "$WORK/src.tar" --alpine-branch v3.23
}

@test "guest-source: bundles each origin's recipe once plus its remote sources, from Alpine's distfiles mirror" {
  run_source
  [ "$status" -eq 0 ]
  run tar -tf "$WORK/src.tar"
  [[ "$output" == *"aports/main/bash/APKBUILD"* ]] || false
  [[ "$output" == *"aports/main/bash/fix.patch"* ]] || false
  [[ "$output" == *"aports/community/ntfs-3g/APKBUILD"* ]] || false
  [[ "$output" == *"distfiles/bash-5.3.3.tar.gz"* ]] || false
  [[ "$output" == *"distfiles/ntfs-3g-2026.2.25.tgz"* ]] || false
  [[ "$output" == *"SOURCES.txt"* ]] || false
  grep -qx 'https://distfiles.alpinelinux.org/distfiles/v3.23/bash-5.3.3.tar.gz' "$WORK/curl.calls"
  [ "$(grep -c 'bash-5.3.3' "$WORK/curl.calls")" -eq 1 ]
}

@test "guest-source: every entry is owned by root, never by the account that built it" {
  run_source
  [ "$status" -eq 0 ]
  run tar -tvf "$WORK/src.tar"
  [ "$status" -eq 0 ]
  ! grep -qw -- "$(id -un)" <<<"$output" || false
  [ -z "$(awk '$3 != "root" || $4 != "root"' <<<"$output")" ]
}

@test "guest-source: SOURCES.txt records the aports commit and the manifest" {
  run_source
  [ "$status" -eq 0 ]
  mkdir "$WORK/x" && tar -xf "$WORK/src.tar" -C "$WORK/x"
  grep -q "aports commit: $(git -C "$APORTS" rev-parse HEAD)" "$WORK/x/SOURCES.txt"
  grep -q 'ntfs-3g-2026.2.25-r0' "$WORK/x/SOURCES.txt"
}

@test "guest-source: falls back to the upstream URL when the mirror lacks a file" {
  sed -i '' 's#https://example.invalid#https://fail-me.invalid#' "$APORTS/community/ntfs-3g/APKBUILD"
  cat > "$WORK/bin/curl" <<EOF
#!/bin/bash
out=""; url=""
while [[ \$# -gt 0 ]]; do case "\$1" in -o) out="\$2"; shift 2 ;; -*) shift ;; *) url="\$1"; shift ;; esac; done
echo "\$url" >> "$WORK/curl.calls"
[[ "\$url" == *distfiles.alpinelinux.org*ntfs-3g* ]] && exit 22
printf '%s' "\$url" > "\$out"
EOF
  run_source
  [ "$status" -eq 0 ]
  grep -q 'https://fail-me.invalid/ntfs-3g/2026.2.25.tgz' "$WORK/curl.calls"
}

@test "guest-source: a recipe whose version differs from the guest is a HARD-STOP" {
  sed -i '' 's/^pkgrel=1/pkgrel=2/' "$APORTS/main/bash/APKBUILD"
  run_source
  [ "$status" -ne 0 ]
  [[ "$output" == *"HARD-STOP"* ]] || false
  [[ "$output" == *"bash"* ]] || false
}

@test "guest-source: a source that can't be fetched anywhere is a HARD-STOP" {
  cat > "$WORK/bin/curl" <<'EOF'
#!/bin/bash
exit 22
EOF
  run_source
  [ "$status" -ne 0 ]
  [[ "$output" == *"HARD-STOP"* ]] || false
  [ ! -e "$WORK/src.tar" ]
}

@test "guest-source: an origin missing from aports is a HARD-STOP" {
  printf 'zzz-1.0-r0 origin=zzz\n' >> "$WORK/manifest.txt"
  run_source
  [ "$status" -ne 0 ]
  [[ "$output" == *"zzz"* ]] || false
}
