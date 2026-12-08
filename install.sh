#!/bin/bash
# install.sh — 2-install-sh (PLAN.md §6, L4, L7, L10).
#
# Installs the CLI + vendored binaries from this repo tree into a stable prefix.
# Refuses non-arm64 (L7). Runtime files are staged to a fresh inode, checked when Mach-O, and
# atomically renamed into place. This avoids executing a partially overwritten binary and avoids
# macOS retaining stale code-signature state on an in-place update. It does not change Gatekeeper,
# SIP, provenance, or any system-wide policy. Verifies anylinuxfs's ad-hoc signature before
# enabling it (build-all.sh already `codesign -s -`
# signs anylinuxfs; vmnet-helper/vmproxy get formally signed by 2-signing, the
# next unit — not duplicated here). NTFSMAC_REPO defaults to khr898/ntfsmac (L10 — the
# repo owner placeholder must never appear literally in this file).
set -uo pipefail

NTFSMAC_REPO="${NTFSMAC_REPO:-khr898/ntfsmac}"
REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &>/dev/null && pwd)"
PREFIX="${NTFSMAC_PREFIX:-/usr/local/ntfsmac}"
# Already-on-PATH convenience symlink (`ntfsmac` works with zero manual PATH setup) — a plain
# dir, never a shell-rc edit, so it works in every new shell immediately, unlike appending to
# .zshrc/.bash_profile which only takes effect after a reload and guesses at the user's shell.
PATH_SYMLINK="${NTFSMAC_PATH_SYMLINK:-/usr/local/bin/ntfsmac}"

refuse_non_arm64() {
  local arch
  arch="$(uname -m)"
  if [[ "$arch" != "arm64" ]]; then
    echo "install.sh: HARD-STOP — ntfsmac requires Apple Silicon (arm64), detected '$arch' (L7)" >&2
    return 1
  fi
}

# insecure_prefix_component <path> [required_uid=0] [stop_at] — prints the first component of
# <path> (itself if it exists, then each ancestor up to /) that is a symlink, not a directory, not
# owned by required_uid, or group/other-writable; returns 1. Prints nothing and returns 0 when the
# chain is clean. Missing components are skipped (the prefix may not exist yet). `stop_at` (tests
# only) ends the walk before that directory. Mirrors the helper's `insecurePathComponent` (audit F7).
insecure_prefix_component() {
  local p="$1" required_uid="${2:-0}" stop_at="${3:-}" owner mode
  while :; do
    [[ -n "$stop_at" && "$p" == "$stop_at" ]] && break
    if [[ -L "$p" ]]; then
      printf '%s\n' "$p"
      return 1
    fi
    if [[ -e "$p" ]]; then
      if [[ ! -d "$p" ]] || ! read -r owner mode < <(/usr/bin/stat -f '%u %Lp' "$p"); then
        printf '%s\n' "$p"
        return 1
      fi
      if [[ "$owner" != "$required_uid" ]] || (( (8#$mode & 8#022) != 0 )); then
        printf '%s\n' "$p"
        return 1
      fi
    fi
    [[ "$p" == "/" ]] && break
    p="$(dirname -- "$p")"
  done
  return 0
}

# refuse_insecure_prefix — as root with the default prefix, every existing component of $PREFIX
# must be root-owned, not group/other-writable and not a symlink. Otherwise a user who can write
# /usr/local (Intel-era Homebrew) could pre-seed or later swap the tree root executes (audit F7).
# An explicit NTFSMAC_PREFIX is a developer/test choice and is not checked. Never fixes ownership
# itself — it prints the command instead.
refuse_insecure_prefix() {
  [[ -n "${NTFSMAC_PREFIX:-}" ]] && return 0
  install_is_root || return 0
  local offending
  if ! offending="$(insecure_prefix_component "$PREFIX" 0)"; then
    echo "install.sh: HARD-STOP — $offending is not a root-owned, non-writable real directory, so files" >&2
    echo "  under $PREFIX could be replaced by a non-root user before root runs them." >&2
    echo "  Fix it, then re-run: sudo chown root:wheel '$offending' && sudo chmod go-w '$offending'" >&2
    echo "  (if it is a symlink, replace it with a real root-owned directory)" >&2
    return 1
  fi
}

verify_signature() {
  local bin="$1"
  if ! codesign -v "$bin" >/dev/null 2>&1; then
    echo "install.sh: HARD-STOP — $bin failed signature verification, refusing to enable" >&2
    return 1
  fi
}

strip_quarantine() {
  xattr -d com.apple.quarantine "$1" >/dev/null 2>&1 || true
}

# Never overwrite a running/signed executable in place. On macOS 26.6.1 that left the old vnode's
# signature state attached to new bytes: `codesign --verify` passed, but the kernel logged
# `load code signature error 2` and killed the process. A same-directory rename is atomic and
# gives the installed payload a fresh inode. Mach-O payloads are verified before publication;
# the guest-only Linux vmproxy is copied through the same atomic path but is not code-signed.
install_runtime_file() {
  local source="$1" destination="$2" staged
  staged="$(mktemp "${destination}.new.XXXXXX")" || return 1
  if ! /bin/cp -X "$source" "$staged"; then
    rm -f "$staged"
    return 1
  fi
  chmod 755 "$staged" || { rm -f "$staged"; return 1; }
  strip_quarantine "$staged"
  if grep -q 'Mach-O' < <(/usr/bin/file "$staged"); then
    verify_signature "$staged" || { rm -f "$staged"; return 1; }
  fi
  /bin/mv -f "$staged" "$destination" || { rm -f "$staged"; return 1; }
}

install_binaries() {
  mkdir -p "$PREFIX/bin" "$PREFIX/libexec"

  install_runtime_file "$REPO_ROOT/vendor/bin/anylinuxfs" "$PREFIX/bin/anylinuxfs" || return 1

  local bin
  for bin in vmnet-helper vmproxy init-rootfs; do
    [[ -f "$REPO_ROOT/vendor/bin/$bin" ]] || continue
    install_runtime_file "$REPO_ROOT/vendor/bin/$bin" "$PREFIX/libexec/$bin" || return 1
  done
  # gvproxy is no longer shipped (mounts are vmnet-only); drop the copy older installs left.
  rm -f "$PREFIX/libexec/gvproxy"

  if [[ -f "$REPO_ROOT/vendor/kernel/Image" ]]; then
    cp "$REPO_ROOT/vendor/kernel/Image" "$PREFIX/libexec/Image" || return 1
  fi
  # Image-4K is no longer shipped (see build/fetch-prebuilt.sh); drop the copy older installs left.
  rm -f "$PREFIX/libexec/Image-4K"

  # modules.squashfs goes in $PREFIX/lib, not $PREFIX/libexec: init-rootfs's own
  # copyLinuxModules() reads it from prefixDir/lib/modules.squashfs (real path, read
  # from vendor/src/anylinuxfs/init-rootfs/main.go — confirmed the only consumer).
  if [[ -f "$REPO_ROOT/vendor/kernel/modules.squashfs" ]]; then
    mkdir -p "$PREFIX/lib"
    cp "$REPO_ROOT/vendor/kernel/modules.squashfs" "$PREFIX/lib/modules.squashfs" || return 1
  fi
}

# install_guest — the guest every release ships (T16c): vendor/guest/guest.tar.zst plus its
# build/guest.lock (sha256 + runtime version), installed to libexec/ntfsmac/guest/ where
# runtime-alpine.sh unpacks it offline on the first mount. Prints "bundled" or "none". A source
# checkout without a built guest installs none (anylinuxfs's network first boot stays available);
# half a guest, or an archive that doesn't match its lock, is a HARD-STOP.
install_guest() {
  local archive="$REPO_ROOT/vendor/guest/guest.tar.zst" lock="$REPO_ROOT/build/guest.lock" dest want sum
  dest="$PREFIX/libexec/ntfsmac/guest"
  # A git checkout has the committed build/guest.lock but no archive (it's git-ignored) until
  # build/build-guest.sh runs. Release trees have no .git, so the half-guest HARD-STOP below holds.
  if [[ ! -e "$archive" && ( ! -e "$lock" || -d "$REPO_ROOT/.git" ) ]]; then
    if [[ -e "$lock" ]]; then
      echo "install.sh: no built guest in this checkout (run build/build-guest.sh to bundle one); the first mount downloads it" >&2
    fi
    rm -rf "$dest"
    echo none
    return 0
  fi
  if [[ ! -f "$archive" || ! -f "$lock" ]]; then
    echo "install.sh: HARD-STOP — the guest archive and build/guest.lock must ship together" >&2
    return 1
  fi
  want="$(awk -F= '$1 == "GUEST_ARCHIVE_SHA256" { print $2; exit }' "$lock")"
  sum="$(shasum -a 256 "$archive" | cut -d' ' -f1)"
  if [[ ! "$want" =~ ^[0-9a-f]{64}$ || "$sum" != "$want" ]]; then
    echo "install.sh: HARD-STOP — the guest archive does not match the sha256 in build/guest.lock" >&2
    return 1
  fi
  rm -rf "$dest"
  mkdir -p "$dest" || return 1
  install -m 644 "$archive" "$dest/guest.tar.zst" || return 1
  install -m 644 "$lock" "$dest/guest.lock" || return 1
  echo bundled
}

install_cli() {
  mkdir -p "$PREFIX/libexec/ntfsmac/commands" "$PREFIX/libexec/ntfsmac/lib" "$PREFIX/libexec/ntfsmac/pf"
  cp "$REPO_ROOT"/cli/commands/*.sh "$PREFIX/libexec/ntfsmac/commands/" || return 1
  cp "$REPO_ROOT"/cli/lib/*.sh "$PREFIX/libexec/ntfsmac/lib/" || return 1
  cp "$REPO_ROOT"/cli/pf/*.tmpl "$PREFIX/libexec/ntfsmac/pf/" || return 1

  # gui/Info.plist is the single product-version source. Keep an exact snapshot beside the
  # installed resolver so CLI-only/Homebrew installs do not depend on an app bundle or duplicate
  # release/build constants in shell code.
  if [[ ! -r "$REPO_ROOT/gui/Info.plist" ]]; then
    echo "install.sh: HARD-STOP — canonical product metadata missing: $REPO_ROOT/gui/Info.plist" >&2
    return 1
  fi
  cp "$REPO_ROOT/gui/Info.plist" "$PREFIX/libexec/ntfsmac/lib/product-info.plist" || return 1

  # Copy lock.sh and sources.lock so ntfsmac diagnose can verify the kernel pin on installed
  # systems — best-effort only: these are diagnostic-only and their absence must never prevent
  # the core CLI (mount/unmount) from installing. The files may be absent from older app bundles
  # that were packaged before build/package-app.sh staged them into cli-src/.
  if [[ -f "$REPO_ROOT/build/lib/lock.sh" ]]; then
    cp "$REPO_ROOT/build/lib/lock.sh" "$PREFIX/libexec/ntfsmac/lib/lock.sh" 2>/dev/null || \
      echo "install.sh: WARN — could not copy build/lib/lock.sh (diagnose kernel-pin check will be unavailable)" >&2
  fi
  if [[ -f "$REPO_ROOT/build/sources.lock" ]]; then
    cp "$REPO_ROOT/build/sources.lock" "$PREFIX/libexec/ntfsmac/sources.lock" 2>/dev/null || \
      echo "install.sh: WARN — could not copy build/sources.lock (diagnose kernel-pin check will be unavailable)" >&2
  fi

  chmod +x "$PREFIX"/libexec/ntfsmac/commands/*.sh || return 1
  [[ -f "$PREFIX/libexec/ntfsmac/lib/lock.sh" ]] && chmod +x "$PREFIX/libexec/ntfsmac/lib/lock.sh"

  local f
  for f in "$PREFIX"/libexec/ntfsmac/commands/*.sh "$PREFIX"/libexec/ntfsmac/lib/*.sh; do
    strip_quarantine "$f"
  done

  cat > "$PREFIX/bin/ntfsmac" <<DISPATCH
#!/bin/bash
# Generated by install.sh — dispatches to \$PREFIX/libexec/ntfsmac/commands/*.sh.
set -u
LIBEXEC="$PREFIX/libexec/ntfsmac"

print_help() {
  cat <<'HELP'
usage: ntfsmac <command> [args...]

commands:
  mount [device] [mount_point]       Mount an NTFS / ext drive (omit device to pick from a list).
                                      Flags: --preserve-private-relay, --fs-driver ntfs-3g|ntfs3, --read-only
  unmount [device|mount_point]       Unmount a drive (omit to pick from active mounts)
  diagnose [--json]                  Read-only health check
  uninstall [--force] [--keep-cache] Remove the CLI, its guest, settings and logs
  help                               Show this message

'ntfsmac uninstall --help' shows uninstall's flags in detail.
HELP
}

sub="\${1:-}"
[[ \$# -gt 0 ]] && shift
case "\$sub" in
  mount) exec "\$LIBEXEC/commands/mount.sh" "\$@" ;;
  unmount) exec "\$LIBEXEC/commands/unmount.sh" "\$@" ;;
  diagnose) exec "\$LIBEXEC/commands/diagnose.sh" "\$@" ;;
  uninstall) exec "\$LIBEXEC/commands/uninstall.sh" "\$@" ;;
  help | --help | -h | "") print_help; exit 0 ;;
  *) echo "ntfsmac: unknown command '\$sub'" >&2; print_help >&2; exit 1 ;;
esac
DISPATCH
  chmod +x "$PREFIX/bin/ntfsmac" || return 1
  strip_quarantine "$PREFIX/bin/ntfsmac"
}

link_into_path() {
  local symlink_dir
  symlink_dir="$(dirname "$PATH_SYMLINK")"
  mkdir -p "$symlink_dir" 2>/dev/null
  if ln -sf "$PREFIX/bin/ntfsmac" "$PATH_SYMLINK" 2>/dev/null; then
    echo "install.sh: linked $PATH_SYMLINK -> $PREFIX/bin/ntfsmac (already on PATH)"
  else
    echo "install.sh: WARN — could not create $PATH_SYMLINK, add $PREFIX/bin to PATH manually" >&2
  fi
}

resolve_target_user() {
  if [[ -n "${NTFSMAC_TARGET_USER:-}" ]]; then
    printf '%s\n' "$NTFSMAC_TARGET_USER"
    return 0
  fi
  if [[ -n "${SUDO_USER:-}" && "$SUDO_USER" != "root" ]]; then
    printf '%s\n' "$SUDO_USER"
    return 0
  fi
  local console_user
  console_user="$(stat -f '%Su' /dev/console 2>/dev/null || true)"
  if [[ -n "$console_user" && "$console_user" != "root" ]]; then
    printf '%s\n' "$console_user"
    return 0
  fi
  id -un 2>/dev/null || whoami 2>/dev/null || echo "root"
}

resolve_target_home() {
  local target_user="${1:-}"
  if [[ -n "${NTFSMAC_TARGET_HOME:-}" ]]; then
    printf '%s\n' "$NTFSMAC_TARGET_HOME"
    return 0
  fi
  if [[ -n "$target_user" && "$target_user" != "root" ]]; then
    local home_dir
    home_dir="$(dscl . -read "/Users/$target_user" NFSHomeDirectory 2>/dev/null | sed -n 's/^NFSHomeDirectory:[[:space:]]*//p' || true)"
    if [[ -n "$home_dir" && -d "$home_dir" ]]; then
      printf '%s\n' "$home_dir"
      return 0
    fi
    if [[ -d "/Users/$target_user" ]]; then
      printf '/Users/%s\n' "$target_user"
      return 0
    fi
  fi
  if [[ -n "${HOME:-}" ]]; then
    printf '%s\n' "$HOME"
    return 0
  fi
  cd ~ 2>/dev/null && pwd || echo "/var/root"
}

# This install's own state folders (T16c/D8): guest + settings, and logs. Kept in step with
# cli/lib/runtime-alpine.sh's runtime_alpine_profile_dir / runtime_alpine_log_dir.
INSTALL_PRODUCT_DIR="ntfsmac-cli"
install_profile_dir() { printf '%s/Library/Application Support/%s\n' "$1" "$INSTALL_PRODUCT_DIR"; }
install_log_dir() { printf '%s/Library/Logs/%s\n' "$1" "$INSTALL_PRODUCT_DIR"; }

# wipe_anylinuxfs_store <target_home> — D10: an update starts this product's guest fresh (the
# bundled or freshly built one is set up again on first mount); settings stay. Legacy
# ~/.anylinuxfs is not touched here: it may be shared with a standalone anylinuxfs, and the first
# mount migrates ntfsmac's own part of it safely (cli/lib/runtime-alpine.sh).
wipe_anylinuxfs_store() {
  local target_home="${1:-}" profile
  if [[ -n "$target_home" ]]; then
    profile="$(install_profile_dir "$target_home")"
    if [[ -d "$profile" && ! -L "$profile" ]]; then
      rm -rf "$profile"/alpine-* 2>/dev/null || true
    fi
  fi

  if [[ -d "/var/root/.anylinuxfs" ]]; then
    rm -rf "/var/root/.anylinuxfs" 2>/dev/null || true
  fi
  return 0
}

# refuse_while_mounted — D10: never replace a runtime underneath a live mount.
refuse_while_mounted() {
  if grep -q . < <(mount -t nfs 2>/dev/null); then
    echo "install.sh: HARD-STOP — an NFS mount is active; unmount it (ntfsmac unmount) and re-run. Nothing was changed." >&2
    return 1
  fi
}

# reset_install_tree — D10: drop every script, marker and template a previous version left in
# libexec/ntfsmac (the guest was already replaced by install_guest), so an update is a fresh install.
reset_install_tree() {
  [[ -d "$PREFIX/libexec/ntfsmac" && ! -L "$PREFIX/libexec/ntfsmac" ]] || return 0
  find "$PREFIX/libexec/ntfsmac" -mindepth 1 -maxdepth 1 ! -name guest -exec rm -rf {} + 2>/dev/null || true
}

# True when running as root. NTFSMAC_INSTALL_ASSUME_ROOT=1 is a test seam that can only make the
# script *stricter* (extra checks, writes dropped to the target user); sudo's env_reset strips it.
install_is_root() {
  [[ $EUID -eq 0 || "${NTFSMAC_INSTALL_ASSUME_ROOT:-}" == "1" ]]
}

# valid_proxy_url <url> — scheme://[user[:pass]@]host[:port][/], nothing else (audit F3). The value
# ends up in config.toml and proxy env vars; rejecting quotes, pipes, spaces, `$`, backticks and
# newlines up front means no later consumer has to be careful with it.
valid_proxy_url() {
  local re='^(https?|socks5h?)://([A-Za-z0-9._~%-]+(:[A-Za-z0-9._~%-]*)?@)?[A-Za-z0-9.-]+(:[0-9]{1,5})?/?$'
  [[ "${1:-}" =~ $re ]]
}

# _write_proxy_config <conf_dir> <proxy_url> — self-contained (no other install.sh functions) so it
# can run under `sudo -u <user> bash -c "$(declare -f _write_proxy_config) ..."`. Refuses symlinks,
# writes a temp file in the same directory and renames it into place.
_write_proxy_config() {
  local conf_dir="$1" proxy_url="$2"
  local conf_file="$conf_dir/config.toml" tmp
  if [[ -L "$conf_dir" || -L "$conf_file" ]]; then
    echo "install.sh: refusing to write proxy config — $conf_dir or $conf_file is a symlink" >&2
    return 1
  fi
  mkdir -p "$conf_dir" || return 1
  tmp="$(mktemp "$conf_dir/config.toml.XXXXXX")" || return 1
  if [[ -f "$conf_file" ]]; then
    # Drop every proxy line inside [network] and put the new one right under the header; other
    # sections (e.g. [alpine] proxy) are left untouched. No [network] section → append one.
    awk -v p="$proxy_url" '
      /^[[:space:]]*\[/ {
        in_net = ($0 ~ /^[[:space:]]*\[network\]/)
        print
        if (in_net && !done) { print "proxy = \"" p "\""; done = 1 }
        next
      }
      in_net && /^[[:space:]]*proxy[[:space:]]*=/ { next }
      { print }
      END { if (!done) { print ""; print "[network]"; print "proxy = \"" p "\"" } }
    ' "$conf_file" > "$tmp" || { rm -f "$tmp"; return 1; }
  else
    printf '[network]\nproxy = "%s"\n' "$proxy_url" > "$tmp" || { rm -f "$tmp"; return 1; }
  fi
  chmod 644 "$tmp" && mv -f "$tmp" "$conf_file" || { rm -f "$tmp"; return 1; }
}

# save_proxy_to_config <target_home> <proxy_url> [target_user] — as root, the write happens as the
# target user, so nothing in their home ever becomes root-owned and no symlink they plant can
# redirect a root write (audit F2/F3).
save_proxy_to_config() {
  local target_home="${1:-}"
  local proxy_url="${2:-}"
  local target_user="${3:-}"
  [[ -z "$target_home" || -z "$proxy_url" ]] && return 0
  if ! valid_proxy_url "$proxy_url"; then
    echo "install.sh: HARD-STOP — invalid proxy URL (expected scheme://[user[:pass]@]host[:port])" >&2
    return 1
  fi

  local conf_dir
  conf_dir="$(install_profile_dir "$target_home")"
  if install_is_root && [[ -n "$target_user" && "$target_user" != "root" ]]; then
    sudo -u "$target_user" /bin/bash -c "$(declare -f _write_proxy_config); _write_proxy_config \"\$1\" \"\$2\"" \
      _ "$conf_dir" "$proxy_url"
  else
    _write_proxy_config "$conf_dir" "$proxy_url"
  fi
}

setup_alpine_environment() {
  if [[ "${NTFSMAC_SKIP_RUNTIME_INIT:-}" == "1" ]]; then
    return 0
  fi

  local target_user="${1:-}"
  local target_home="${2:-}"
  local target_proxy="${3:-}"

  echo "install.sh: setting up microVM environment and installing Alpine runtime (takes ~1-2 min)..."

  local target_uid target_gid
  target_uid="$(id -u "$target_user" 2>/dev/null || echo "501")"
  target_gid="$(id -g "$target_user" 2>/dev/null || echo "20")"

  local profile_dir log_dir
  profile_dir="$(install_profile_dir "$target_home")"
  log_dir="$(install_log_dir "$target_home")"
  if [[ -z "$target_proxy" ]]; then
    if [[ -f "$profile_dir/config.toml" ]]; then
      target_proxy="$(awk -F'=' '
        /^\[network\]/ { in_net=1; in_alp=0; next }
        /^\[alpine\]/ { in_alp=1; in_net=0; next }
        /^\[/ { in_net=0; in_alp=0; next }
        (in_net || in_alp) && /^[[:space:]]*proxy[[:space:]]*=/ {
          val = $2
          gsub(/^[[:space:]]*["\047]|["\047][[:space:]]*$/, "", val)
          print val
          exit
        }
      ' "$profile_dir/config.toml" 2>/dev/null || true)"
    fi
  fi
  if [[ -z "$target_proxy" ]]; then
    target_proxy="${NTFSMAC_PROXY:-${HTTP_PROXY:-${http_proxy:-}}}"
  fi

  local anylinuxfs_bin="${NTFSMAC_ANYLINUXFS_BIN:-$PREFIX/bin/anylinuxfs}"
  if [[ -x "$anylinuxfs_bin" ]]; then
    if [[ $EUID -eq 0 && "$target_user" != "root" ]]; then
      sudo -u "$target_user" \
        HOME="$target_home" \
        NTFSMAC_PROFILE_DIR="$profile_dir" \
        NTFSMAC_LOG_DIR="$log_dir" \
        HTTP_PROXY="${target_proxy:-${HTTP_PROXY:-}}" \
        HTTPS_PROXY="${target_proxy:-${HTTPS_PROXY:-}}" \
        http_proxy="${target_proxy:-${http_proxy:-}}" \
        https_proxy="${target_proxy:-${https_proxy:-}}" \
        NTFSMAC_PROXY="${target_proxy:-${NTFSMAC_PROXY:-}}" \
        "$anylinuxfs_bin" init || {
        echo "install.sh: WARN — anylinuxfs init encountered an issue (runtime will initialize on first mount)" >&2
        return 0
      }
    else
      SUDO_USER="$target_user" \
      SUDO_UID="$target_uid" \
      SUDO_GID="$target_gid" \
      HOME="$target_home" \
      NTFSMAC_PROFILE_DIR="$profile_dir" \
      NTFSMAC_LOG_DIR="$log_dir" \
      HTTP_PROXY="${target_proxy:-${HTTP_PROXY:-}}" \
      HTTPS_PROXY="${target_proxy:-${HTTPS_PROXY:-}}" \
      http_proxy="${target_proxy:-${http_proxy:-}}" \
      https_proxy="${target_proxy:-${https_proxy:-}}" \
      NTFSMAC_PROXY="${target_proxy:-${NTFSMAC_PROXY:-}}" \
      "$anylinuxfs_bin" init || {
        echo "install.sh: WARN — anylinuxfs init encountered an issue (runtime will initialize on first mount)" >&2
        return 0
      }
    fi
  fi

  # No `chown -R` of the profile folder here (audit F2): that tree is user-writable, and macOS lets a
  # user hardlink root-owned files into it, so a root recursive chown would hand those files to
  # the user. `anylinuxfs init` above already runs as the target user, so its output is theirs.

  echo "install.sh: environment setup complete — Alpine Linux runtime is ready."
}

main() {
  # Self-elevate to root: the privileged helper and system rely on root:wheel ownership and
  # strict non-writability for security. Only tests opt out via NTFSMAC_SKIP_ROOT_CHECK=1.
  if [[ "${NTFSMAC_SKIP_ROOT_CHECK:-}" != "1" && $EUID -ne 0 ]]; then
    exec sudo -k \
      HTTP_PROXY="${HTTP_PROXY:-}" \
      HTTPS_PROXY="${HTTPS_PROXY:-}" \
      ALL_PROXY="${ALL_PROXY:-}" \
      http_proxy="${http_proxy:-}" \
      https_proxy="${https_proxy:-}" \
      all_proxy="${all_proxy:-}" \
      NTFSMAC_PROXY="${NTFSMAC_PROXY:-}" \
      "$0" "$@"
  fi

  # `--no-path-link`: the GUI's privileged helper runs this same script (already root, via
  # `HelperService.stageCLI`) to stage the CLI in the background on first helper install — per
  # explicit product decision, a GUI-only install must not expose `ntfsmac` on a Terminal PATH
  # the user never asked for. Standalone/tap installs (no flag) keep the symlink unchanged.
  local skip_link=""
  local cli_proxy=""
  # D8: `--product app --prefix <runtime>` is how the GUI's helper stages its own runtime tree,
  # separate from any CLI install; it never links onto PATH and keeps its own folders.
  local product="cli"
  local i=1
  while [[ $i -le $# ]]; do
    local arg="${!i}"
    case "$arg" in
      --no-path-link)
        skip_link=1
        ;;
      --proxy)
        i=$((i + 1))
        cli_proxy="${!i:-}"
        ;;
      --proxy=*)
        cli_proxy="${arg#--proxy=}"
        ;;
      --product)
        i=$((i + 1))
        product="${!i:-}"
        ;;
      --prefix)
        i=$((i + 1))
        PREFIX="${!i:-}"
        if [[ "$PREFIX" != /* ]]; then
          echo "install.sh: HARD-STOP — --prefix needs an absolute path; nothing installed" >&2
          exit 1
        fi
        ;;
    esac
    i=$((i + 1))
  done

  case "$product" in
    cli) ;;
    app)
      skip_link=1
      INSTALL_PRODUCT_DIR="ntfsmac-app"
      ;;
    *)
      echo "install.sh: HARD-STOP — --product must be cli or app; nothing installed" >&2
      exit 1
      ;;
  esac

  if [[ -n "$cli_proxy" ]] && ! valid_proxy_url "$cli_proxy"; then
    echo "install.sh: HARD-STOP — invalid proxy URL (expected scheme://[user[:pass]@]host[:port]); nothing installed" >&2
    exit 1
  fi

  refuse_non_arm64 || exit 1
  refuse_insecure_prefix || exit 1
  refuse_while_mounted || exit 1
  # The guest is checked first so a bad one stops the install before anything else is written.
  local guest
  guest="$(install_guest)" || exit 1
  reset_install_tree
  install_binaries || exit 1
  install_cli || exit 1
  if [[ "$product" == app ]]; then
    printf 'app\n' > "$PREFIX/libexec/ntfsmac/product" || exit 1
  else
    rm -f "$PREFIX/libexec/ntfsmac/product"
  fi

  # Enforce root:wheel ownership and strip group/other write permissions.
  if [[ $EUID -eq 0 ]]; then
    chown -R root:wheel "$PREFIX" 2>/dev/null || true
    chmod -R u=rwX,go=rX "$PREFIX" 2>/dev/null || true
    chmod -R go-w "$PREFIX" 2>/dev/null || true
  fi

  [[ -z "$skip_link" ]] && link_into_path

  local target_user target_home
  target_user="$(resolve_target_user)"
  target_home="$(resolve_target_home "$target_user")"

  if [[ -n "$cli_proxy" ]]; then
    save_proxy_to_config "$target_home" "$cli_proxy" "$target_user" || \
      echo "install.sh: WARN — proxy not saved to config.toml" >&2
  fi

  wipe_anylinuxfs_store "$target_home"
  if [[ "$guest" == bundled ]]; then
    echo "install.sh: bundled guest installed — the first mount sets it up offline"
  else
    setup_alpine_environment "$target_user" "$target_home" "$cli_proxy"
  fi

  echo "install.sh: installed to $PREFIX (NTFSMAC_REPO=$NTFSMAC_REPO)"
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
