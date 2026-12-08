#!/usr/bin/env bats
# tests/build/package-app.bats — build/package-app.sh acceptance checks.
#
# Assembles dist/ntfsmac.app from the swift build release binaries + gui/Info.plist +
# gui/Resources/AppIcon.icns + the privileged helper. Ad-hoc signs everything (L4).

setup() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  SCRIPT="$REPO_ROOT/build/package-app.sh"

  RELEASE_DIR="$(mktemp -d)"
  OUT_DIR="$(mktemp -d)"

  # Real Mach-O fixtures (codesign needs a real binary) standing in for the swift-build
  # release output, named exactly what `swift build -c release` would produce.
  cp /bin/echo "$RELEASE_DIR/ntfsmac-gui"
  local mock_c="$(mktemp).c"
  printf '#include <stdio.h>\n#include <string.h>\nint main(int argc, char **argv) {\n  if (argc > 1 && strcmp(argv[1], "--print-tree-hash") == 0) {\n    printf("mocktreehash1234567890abcdef123\\n");\n  }\n  return 0;\n}\n' > "$mock_c"
  if command -v xcrun >/dev/null 2>&1; then
    xcrun --sdk macosx clang "$mock_c" -o "$RELEASE_DIR/ntfsmac-helper"
  else
    clang "$mock_c" -o "$RELEASE_DIR/ntfsmac-helper"
  fi
  rm -f "$mock_c"
  chmod +x "$RELEASE_DIR/ntfsmac-gui" "$RELEASE_DIR/ntfsmac-helper"

  export NTFSMAC_SWIFT_RELEASE_DIR="$RELEASE_DIR"
  export NTFSMAC_APP_OUT_DIR="$OUT_DIR"
  export NTFSMAC_SKIP_SWIFT_BUILD=1
  APP="$OUT_DIR/ntfsmac.app"

  # T16c: a stand-in bundled guest pinned to this checkout's runtime version.
  (
    source "$REPO_ROOT/build/lib/lock.sh"
    source "$REPO_ROOT/cli/lib/runtime-alpine.sh"
    runtime_alpine_load
    printf 'guest' > "$OUT_DIR/guest.tar.zst"
    printf 'GUEST_ARCHIVE_SHA256=%s\nGUEST_RUNTIME_VERSION=%s\n' \
      "$(shasum -a 256 "$OUT_DIR/guest.tar.zst" | cut -d' ' -f1)" "$ALPINE_RUNTIME_VERSION" > "$OUT_DIR/guest.lock"
  )
  export NTFSMAC_GUEST_ARCHIVE="$OUT_DIR/guest.tar.zst" NTFSMAC_GUEST_LOCK="$OUT_DIR/guest.lock"
}

teardown() {
  rm -rf "$RELEASE_DIR" "$OUT_DIR"
}

@test "package-app.sh exists and is executable" {
  [ -x "$SCRIPT" ]
}

@test "assembles ntfsmac.app with the expected bundle structure" {
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  [ -d "$APP" ]
  [ -f "$APP/Contents/Info.plist" ]
  [ -f "$APP/Contents/MacOS/ntfsmac-gui" ]
  [ -f "$APP/Contents/Resources/AppIcon.icns" ]
  [ -f "$APP/Contents/Resources/cli-src/cli/pf/ntfsmac.anchor.tmpl" ]
  [ -f "$APP/Contents/Library/LaunchServices/com.khr898.ntfsmac.helper" ]
}

@test "Contents/Info.plist declares CFBundleExecutable matching the launcher binary" {
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  run /usr/libexec/PlistBuddy -c "Print :CFBundleExecutable" "$APP/Contents/Info.plist"
  [ "$status" -eq 0 ]
  [ "$output" = "ntfsmac-gui" ]
}

@test "GUI Info.plist is the single product version source for helper and CLI diagnostics" {
  # shellcheck source=../../cli/lib/version.sh
  source "$REPO_ROOT/cli/lib/version.sh"
  ntfsmac_load_product_version "$REPO_ROOT"
  run /usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$REPO_ROOT/gui/Info.plist"
  [ "$status" -eq 0 ]
  [ "$output" = "$NTFSMAC_VERSION" ]
  run /usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$REPO_ROOT/gui/Info.plist"
  [ "$output" = "$NTFSMAC_BUILD_VERSION" ]
  run /usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$REPO_ROOT/helper/Info.plist"
  [ "$output" = "$NTFSMAC_VERSION" ]
  run /usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$REPO_ROOT/helper/Info.plist"
  [ "$output" = "$NTFSMAC_BUILD_VERSION" ]
}

@test "package-app hard-stops before build when canonical version metadata drifts" {
  local mismatched_info="$OUT_DIR/mismatched-Info.plist"
  cp "$REPO_ROOT/gui/Info.plist" "$mismatched_info"
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString 999" "$mismatched_info"
  NTFSMAC_PRODUCT_INFO_PLIST_OVERRIDE="$mismatched_info" run "$SCRIPT"
  [ "$status" -ne 0 ]
  [[ "$output" == *"does not match app version"* ]]
}

@test "ad-hoc signs the helper binary, the gui binary, and the outer bundle" {
  run "$SCRIPT"
  [ "$status" -eq 0 ]

  run codesign -dv "$APP/Contents/Library/LaunchServices/com.khr898.ntfsmac.helper"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Signature=adhoc"* ]] || false

  run codesign -dv "$APP/Contents/MacOS/ntfsmac-gui"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Signature=adhoc"* ]] || false

  run codesign -dv "$APP"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Signature=adhoc"* ]]
}

@test "Package.swift embeds the helper's Info.plist/launchd.plist sections SMJobBless needs" {
  # The Mach-O __info_plist/__launchd_plist sections are added at `swift build` link time
  # (Package.swift's linkerSettings on the ntfsmac-helper target), not by this script — this
  # script only copies+signs the already-linked binary. A fixture binary standing in for the
  # real swift-build output has no such sections, so verify the linker wiring statically
  # instead of otool-ing a fixture that was never actually linked with these flags.
  run grep -c -- '__info_plist' "$REPO_ROOT/Package.swift"
  [ "$status" -eq 0 ]
  run grep -c -- '__launchd_plist' "$REPO_ROOT/Package.swift"
  [ "$status" -eq 0 ]
}

@test "still ad-hoc only — never a real Developer ID / paid cert signing identity (L4)" {
  run grep -E -- '-s\s+"?[A-Za-z0-9]' "$SCRIPT"
  [ "$status" -ne 0 ]
}

@test "fails clearly when the swift release binaries are missing" {
  rm -f "$RELEASE_DIR/ntfsmac-gui"
  run "$SCRIPT"
  [ "$status" -ne 0 ]
  [[ "$output" == *"HARD-STOP"* ]]
}

@test "ships the bundled guest in cli-src and hard-stops without one" {
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  cmp "$NTFSMAC_GUEST_ARCHIVE" "$APP/Contents/Resources/cli-src/vendor/guest/guest.tar.zst"
  cmp "$NTFSMAC_GUEST_LOCK" "$APP/Contents/Resources/cli-src/build/guest.lock"
  rm -rf "$APP"
  NTFSMAC_GUEST_ARCHIVE="$OUT_DIR/missing.tar.zst" run "$SCRIPT"
  [ "$status" -ne 0 ]
  [[ "$output" == *"bundled guest"* ]]
}

@test "package-app: shipped binaries carry no build-machine paths (debug info is stripped)" {
  # A debug build records its source and object paths, e.g. /Users/<name>/Projects/...
  local src_dir="$RELEASE_DIR/leakmarker-src"
  mkdir -p "$src_dir"
  printf 'int main(void) { return 0; }\n' > "$src_dir/gui.c"
  (cd "$src_dir" && xcrun --sdk macosx clang -g -c gui.c -o gui.o && xcrun --sdk macosx clang gui.o -o "$RELEASE_DIR/ntfsmac-gui")
  grep -qaF leakmarker-src "$RELEASE_DIR/ntfsmac-gui"
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  ! grep -qaF leakmarker-src "$APP/Contents/MacOS/ntfsmac-gui" || false
  codesign --verify --strict "$APP/Contents/MacOS/ntfsmac-gui"
}

@test "package-app: a shipped binary that still names this checkout is a HARD-STOP" {
  grep -qF 'shipped binaries must not name this machine' "$SCRIPT"
}
