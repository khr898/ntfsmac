#!/bin/bash
# Shared Alpine runtime contract for build, mount, and diagnostics.
#
# Callers source build/lib/lock.sh first, then call runtime_alpine_load. The exact runtime image,
# cache directory, and rootfs marker are all derived from sources.lock; none may float independently.
# The cache directory is versioned so upgrades and rollbacks are side-by-side.
#
# Where state lives (T16c, D8): the CLI and the GUI are separate products and share nothing. Each
# keeps its guest caches + config.toml in ~/Library/Application Support/ntfsmac-<product> and its
# logs in ~/Library/Logs/ntfsmac-<product>, handed to anylinuxfs through NTFSMAC_PROFILE_DIR /
# NTFSMAC_LOG_DIR (build/lib/patch-profile-dir.sh). <product> is "cli" unless the install tree
# carries a `product` file saying "app" (the GUI's private runtime). ~/.anylinuxfs is legacy: its
# settings are copied over once, and ntfsmac's caches there are removed once the new guest works.

# Guest setup profile (see build/lib/guest-profile.sh): hash of the files that decide what the
# first-boot guest setup installs and prunes. The build HARD-STOPs if this drifts from those files.
NTFSMAC_GUEST_PROFILE="3e9461014748"

runtime_alpine_load() {
  if ! command -v lock_get >/dev/null 2>&1; then
    echo "runtime-alpine: lock_get is unavailable (source build/lib/lock.sh first)" >&2
    return 1
  fi

  local tag digest commit digest_hex
  tag="$(lock_get ALPINE_TAG)" || return 1
  digest="$(lock_get ALPINE_DIGEST)" || return 1
  commit="$(lock_get ANYLINUXFS_COMMIT)" || return 1

  case "$tag" in
    TODO-UNRESOLVED)
      echo "runtime-alpine: HARD-STOP — ALPINE_TAG is unresolved in sources.lock" >&2
      return 1
      ;;
    ''|*[!A-Za-z0-9._-]*)
      echo "runtime-alpine: HARD-STOP — invalid ALPINE_TAG in sources.lock" >&2
      return 1
      ;;
  esac
  case "$digest" in
    TODO-UNRESOLVED)
      echo "runtime-alpine: HARD-STOP — ALPINE_DIGEST is unresolved in sources.lock" >&2
      return 1
      ;;
    sha256:*) digest_hex="${digest#sha256:}" ;;
    *)
      echo "runtime-alpine: HARD-STOP — ALPINE_DIGEST must be a sha256 digest" >&2
      return 1
      ;;
  esac
  if [[ ${#digest_hex} -ne 64 ]] || [[ "$digest_hex" == *[!0-9a-f]* ]]; then
    echo "runtime-alpine: HARD-STOP — ALPINE_DIGEST must contain 64 lowercase hexadecimal characters" >&2
    return 1
  fi
  if [[ "$commit" == "TODO-UNRESOLVED" ]]; then
    echo "runtime-alpine: HARD-STOP — ANYLINUXFS_COMMIT is unresolved in sources.lock" >&2
    return 1
  fi
  if [[ ${#commit} -ne 40 ]] || [[ "$commit" == *[!0-9a-f]* ]]; then
    echo "runtime-alpine: HARD-STOP — ANYLINUXFS_COMMIT must contain 40 lowercase hexadecimal characters" >&2
    return 1
  fi

  ALPINE_RUNTIME_TAG="$tag"
  ALPINE_RUNTIME_DIGEST="$digest"
  # containers/image rejects a Docker reference containing both tag and digest. The pull uses the
  # immutable digest-only reference; build/init-rootfs.sh separately proves that ALPINE_TAG's arm64
  # manifest resolves to this exact digest before either runtime binary is produced.
  ALPINE_RUNTIME_REF="docker.io/library/alpine@${digest}"
  ALPINE_RUNTIME_BASE_DIR="alpine-${tag}-${digest_hex:0:12}-${commit:0:12}-g${NTFSMAC_GUEST_PROFILE:0:8}"
  ALPINE_RUNTIME_VERSION="ntfsmac-alpine-v2|tag=${tag}|digest=${digest}|anylinuxfs=${commit}|guest=${NTFSMAC_GUEST_PROFILE}"
  export ALPINE_RUNTIME_TAG ALPINE_RUNTIME_DIGEST ALPINE_RUNTIME_REF
  export ALPINE_RUNTIME_BASE_DIR ALPINE_RUNTIME_VERSION
}

runtime_alpine_resolve_home() {
  if [[ -n "${NTFSMAC_RUNTIME_HOME_OVERRIDE:-}" ]]; then
    printf '%s\n' "$NTFSMAC_RUNTIME_HOME_OVERRIDE"
    return 0
  fi

  local target_user="${SUDO_USER:-}"
  local euid="${NTFSMAC_TEST_EUID:-${EUID:-$(id -u)}}"
  if [[ "$euid" -eq 0 && -n "$target_user" && "$target_user" =~ ^[a-zA-Z0-9_.-]+$ ]]; then
    local home_dir
    home_dir="$(dscl . -read "/Users/$target_user" NFSHomeDirectory 2>/dev/null | sed -n 's/^NFSHomeDirectory:[[:space:]]*//p' || true)"
    if [[ -n "$home_dir" && -d "$home_dir" ]]; then
      printf '%s\n' "$home_dir"
      return 0
    fi
  fi

  if [[ -n "${HOME:-}" && -d "${HOME:-}" ]]; then
    printf '%s\n' "$HOME"
    return 0
  fi

  local fallback
  fallback="$(cd ~ 2>/dev/null && pwd)"
  if [[ -n "$fallback" ]]; then
    printf '%s\n' "$fallback"
    return 0
  fi

  printf '%s\n' "${HOME:-}"
}
export -f runtime_alpine_resolve_home 2>/dev/null || true

_RUNTIME_ALPINE_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)"

# Prints "ntfsmac-cli" or "ntfsmac-app". NTFSMAC_PRODUCT (cli|app) wins, then the install tree's
# `product` file next to lib/; anything else is the CLI.
runtime_alpine_product() {
  local product="${NTFSMAC_PRODUCT:-}"
  if [[ -z "$product" && -f "$_RUNTIME_ALPINE_LIB_DIR/../product" && ! -L "$_RUNTIME_ALPINE_LIB_DIR/../product" ]]; then
    product="$(tr -d '[:space:]' < "$_RUNTIME_ALPINE_LIB_DIR/../product" 2>/dev/null || true)"
  fi
  case "$product" in
    app) printf 'ntfsmac-app\n' ;;
    *) printf 'ntfsmac-cli\n' ;;
  esac
}

runtime_alpine_profile_dir() {
  printf '%s/Library/Application Support/%s\n' "$1" "$(runtime_alpine_product)"
}

runtime_alpine_log_dir() {
  printf '%s/Library/Logs/%s\n' "$1" "$(runtime_alpine_product)"
}

runtime_alpine_legacy_dir() {
  printf '%s/.anylinuxfs\n' "$1"
}

runtime_alpine_cache_path() {
  local runtime_home="${1:-}"
  if [[ -z "$runtime_home" ]]; then
    runtime_home="$(runtime_alpine_resolve_home)"
  fi
  printf '%s/%s\n' "$(runtime_alpine_profile_dir "$runtime_home")" "$ALPINE_RUNTIME_BASE_DIR"
}

# _runtime_alpine_as_owner <home> <command...> — runs the command as the home's owner when this
# process is root (sudo mount/unmount, GUI helper), so nothing in the user's home becomes
# root-owned and no symlink planted there can redirect a root write (audit F2).
_runtime_alpine_as_owner() {
  local home="$1"; shift
  local euid="${NTFSMAC_TEST_EUID:-${EUID:-$(id -u)}}" owner
  if [[ "$euid" -eq 0 ]]; then
    owner="$(stat -f %Su "$home" 2>/dev/null || true)"
    if [[ ! "$owner" =~ ^[a-zA-Z0-9_.-]+$ || "$owner" == "root" ]]; then
      echo "runtime-alpine: refusing to write into a home not owned by a regular user" >&2
      return 1
    fi
    sudo -u "$owner" "$@"
  else
    "$@"
  fi
}

# runtime_alpine_use_dirs <home> — creates this product's profile and log folders (as the user,
# 0700, refusing symlinks) and exports them for every anylinuxfs/init-rootfs started afterwards.
runtime_alpine_use_dirs() {
  local home="$1" dir
  [[ -n "$home" && -d "$home" ]] || return 1
  for dir in "$(runtime_alpine_profile_dir "$home")" "$(runtime_alpine_log_dir "$home")"; do
    if [[ -L "$dir" ]]; then
      echo "runtime-alpine: refusing to use $dir — it is a symlink" >&2
      return 1
    fi
    [[ -d "$dir" ]] && continue
    _runtime_alpine_as_owner "$home" /bin/mkdir -p -m 700 "$dir" || return 1
  done
  NTFSMAC_PROFILE_DIR="$(runtime_alpine_profile_dir "$home")"
  NTFSMAC_LOG_DIR="$(runtime_alpine_log_dir "$home")"
  export NTFSMAC_PROFILE_DIR NTFSMAC_LOG_DIR
}

# True when Homebrew's standalone anylinuxfs formula is installed: it shares ~/.anylinuxfs and
# ~/Library/Logs/anylinuxfs*.log with old ntfsmac releases, so those are then never deleted.
runtime_alpine_standalone_anylinuxfs() {
  local cellar
  for cellar in ${NTFSMAC_UPSTREAM_ANYLINUXFS_CELLARS:-/opt/homebrew/Cellar/anylinuxfs}; do
    [[ -d "$cellar" ]] && return 0
  done
  return 1
}

# _runtime_alpine_copy_legacy_settings <legacy_dir> <profile_dir> — self-contained (runs as the
# user via `bash -c "$(declare -f ...)"`). Copies config.toml and the VM-sizing marker once, never
# over a file the new folder already has, never through a symlink.
_runtime_alpine_copy_legacy_settings() {
  local legacy="$1" profile="$2" name
  [[ -d "$legacy" && ! -L "$legacy" && -d "$profile" && ! -L "$profile" ]] || return 0
  for name in config.toml ntfsmac-vm-sizing; do
    [[ -f "$legacy/$name" && ! -L "$legacy/$name" ]] || continue
    [[ -e "$profile/$name" || -L "$profile/$name" ]] && continue
    /bin/cp -p "$legacy/$name" "$profile/$name" || return 1
  done
}

# _runtime_alpine_remove_legacy <legacy_dir> <logs_parent> <keep_shared> — self-contained, runs as
# the user. Removes only what ntfsmac created in ~/.anylinuxfs: its versioned guest caches and
# preserved copies, plus (unless the standalone anylinuxfs formula still uses them) the plain
# "alpine" cache, config.toml, the sizing marker and ~/Library/Logs/anylinuxfs*.log. Anything else
# stays, and so does the folder holding it. Prints "removed", "kept_other" or nothing.
_runtime_alpine_remove_legacy() {
  local legacy="$1" logs="$2" keep_shared="$3" entry name
  [[ -d "$legacy" && ! -L "$legacy" ]] || return 0
  for entry in "$legacy"/* "$legacy"/.[!.]*; do
    [[ -e "$entry" || -L "$entry" ]] || continue
    name="${entry##*/}"
    if [[ "$name" =~ ^alpine-[A-Za-z0-9._-]+-[0-9a-f]{12}-[0-9a-f]{12}(-g[0-9a-f]{8})?(\.preserved-[0-9]{8}T[0-9]{6}Z(-[0-9]+)?)?$ && -d "$entry" && ! -L "$entry" ]]; then
      rm -rf -- "$entry"
    elif [[ "$keep_shared" != 1 && "$name" == alpine && -d "$entry" && ! -L "$entry" ]]; then
      rm -rf -- "$entry"
    elif [[ "$keep_shared" != 1 && ( "$name" == config.toml || "$name" == ntfsmac-vm-sizing ) && -f "$entry" && ! -L "$entry" ]]; then
      rm -f -- "$entry"
    fi
  done
  if [[ "$keep_shared" != 1 && -d "$logs" && ! -L "$logs" ]]; then
    for entry in "$logs"/anylinuxfs*.log; do
      [[ -f "$entry" && ! -L "$entry" ]] && rm -f -- "$entry"
    done
  fi
  if rmdir "$legacy" 2>/dev/null; then
    printf 'removed\n'
  else
    printf 'kept_other\n'
  fi
}

# runtime_alpine_legacy_state <home> — "none", "ntfsmac_only" or "other_content" (diagnose).
runtime_alpine_legacy_state() {
  local legacy entry name
  legacy="$(runtime_alpine_legacy_dir "$1")"
  [[ -e "$legacy" || -L "$legacy" ]] || { printf 'none\n'; return 0; }
  [[ -d "$legacy" && ! -L "$legacy" ]] || { printf 'other_content\n'; return 0; }
  for entry in "$legacy"/* "$legacy"/.[!.]*; do
    [[ -e "$entry" || -L "$entry" ]] || continue
    name="${entry##*/}"
    case "$name" in
      alpine|alpine-*|config.toml|ntfsmac-vm-sizing) ;;
      *) printf 'other_content\n'; return 0 ;;
    esac
  done
  printf 'ntfsmac_only\n'
}

# The one-time move off ~/.anylinuxfs, in two steps: runtime_alpine_copy_legacy_settings <home>
# copies settings before anything else runs; runtime_alpine_remove_legacy <home> deletes the old
# caches only once this product's guest is verified and no VM runs (same guard as the
# superseded-cache cleanup).
runtime_alpine_copy_legacy_settings() {
  local home="$1"
  _runtime_alpine_as_owner "$home" /bin/bash -c \
    "$(declare -f _runtime_alpine_copy_legacy_settings); _runtime_alpine_copy_legacy_settings \"\$@\"" \
    copy-legacy "$(runtime_alpine_legacy_dir "$home")" "$(runtime_alpine_profile_dir "$home")"
}

runtime_alpine_remove_legacy() {
  local home="$1" keep=0 result
  [[ -d "$(runtime_alpine_legacy_dir "$home")" ]] || return 0
  runtime_alpine_vm_running && return 0
  runtime_alpine_standalone_anylinuxfs && keep=1
  result="$(_runtime_alpine_as_owner "$home" /bin/bash -c \
    "$(declare -f _runtime_alpine_remove_legacy); _runtime_alpine_remove_legacy \"\$@\"" \
    remove-legacy "$(runtime_alpine_legacy_dir "$home")" "$home/Library/Logs" "$keep")" || return 0
  case "$result" in
    removed) echo "mount: removed the old ~/.anylinuxfs folder (ntfsmac now keeps its guest in Application Support)" >&2 ;;
    kept_other) echo "mount: removed ntfsmac's old guest caches from ~/.anylinuxfs; other files there were left alone" >&2 ;;
  esac
  return 0
}

# Prints one fixed, privacy-safe state token. It never prints paths or cache contents.
runtime_alpine_cache_state() {
  local runtime_home="${1:-}" base
  if [[ -z "$runtime_home" ]]; then
    runtime_home="$(runtime_alpine_resolve_home)"
  fi
  base="$(runtime_alpine_cache_path "$runtime_home")"

  if [[ ! -e "$base" && ! -L "$base" ]]; then
    if compgen -G "$(runtime_alpine_legacy_dir "$runtime_home")/alpine*" >/dev/null; then
      printf 'migration_available\n'
    else
      printf 'not_initialized\n'
    fi
    return 0
  fi
  runtime_alpine_dir_state "$base"
}

# runtime_alpine_dir_state <cache dir> — the same checks anylinuxfs makes before it skips its own
# first-boot setup (vm_image.rs init_rootfs): a dir passing them is used as-is, offline.
runtime_alpine_dir_state() {
  local base="$1" marker fstab required
  if [[ -L "$base" || ! -d "$base" ]]; then
    printf 'invalid\n'
    return 0
  fi

  marker="$base/rootfs.ver"
  if [[ ! -f "$marker" ]]; then
    printf 'incomplete\n'
    return 0
  fi
  if [[ "$(tr -d '\r\n' < "$marker" 2>/dev/null)" != "$ALPINE_RUNTIME_VERSION" ]]; then
    printf 'mismatch\n'
    return 0
  fi

  for required in bin/bash usr/sbin/rpc.nfsd usr/local/bin/entrypoint.sh vmproxy; do
    if [[ ! -e "$base/rootfs/$required" ]]; then
      printf 'incomplete\n'
      return 0
    fi
  done
  fstab="$base/rootfs/etc/fstab"
  if [[ ! -f "$fstab" ]] || ! grep -q 'rpc_pipefs' "$fstab" || ! grep -q 'nfsd' "$fstab"; then
    printf 'incomplete\n'
    return 0
  fi

  printf 'initialized\n'
}

runtime_alpine_preserve_cache() {
  local base="$1" stamp destination suffix=0
  stamp="$(date -u '+%Y%m%dT%H%M%SZ')"
  destination="${base}.preserved-${stamp}"
  while [[ -e "$destination" || -L "$destination" ]]; do
    suffix=$((suffix + 1))
    destination="${base}.preserved-${stamp}-${suffix}"
  done
  if ! mv -- "$base" "$destination"; then
    echo "mount: FATAL — could not preserve an incompatible Alpine runtime cache; refusing to overwrite it" >&2
    return 1
  fi
  echo "mount: preserved the incompatible Alpine runtime cache; a fresh pinned cache will be initialized side-by-side" >&2
}

# True while any anylinuxfs VM (or one of its helpers) runs: an older cache may still back it.
runtime_alpine_vm_running() {
  pgrep -x anylinuxfs >/dev/null 2>&1 || pgrep -x vmnet-helper >/dev/null 2>&1
}

# Removes guest caches this one supersedes: older ntfsmac-versioned caches and preserved copies.
# Runs only after the current cache is verified complete, and never while a VM runs. Touches only
# real directories directly in this product's profile folder whose names match ntfsmac's versioned
# pattern; config.toml and everything else are left alone.
runtime_alpine_cleanup_superseded() {
  local runtime_home="$1" parent current entry name removed=0
  parent="$(runtime_alpine_profile_dir "$runtime_home")"
  current="$ALPINE_RUNTIME_BASE_DIR"
  [[ -d "$parent" && ! -L "$parent" ]] || return 0
  if runtime_alpine_vm_running; then
    return 0
  fi
  for entry in "$parent"/alpine-*; do
    name="${entry##*/}"
    [[ "$name" == "$current" ]] && continue
    [[ -d "$entry" && ! -L "$entry" ]] || continue
    [[ "$name" =~ ^alpine-[A-Za-z0-9._-]+-[0-9a-f]{12}-[0-9a-f]{12}(-g[0-9a-f]{8})?(\.preserved-[0-9]{8}T[0-9]{6}Z(-[0-9]+)?)?$ ]] || continue
    if rm -rf -- "$entry"; then
      removed=$((removed + 1))
    fi
  done
  if (( removed > 0 )); then
    echo "mount: removed $removed superseded Alpine runtime cache(s)" >&2
  fi
  return 0
}

# The guest archive this install ships (T16c): <install tree>/guest/{guest.tar.zst,guest.lock},
# next to lib/. NTFSMAC_GUEST_ARCHIVE_DIR overrides it for tests, never as root.
runtime_alpine_guest_dir() {
  local euid="${NTFSMAC_TEST_EUID:-${EUID:-$(id -u)}}"
  if [[ "$euid" -ne 0 && -n "${NTFSMAC_GUEST_ARCHIVE_DIR:-}" ]]; then
    printf '%s\n' "$NTFSMAC_GUEST_ARCHIVE_DIR"
  else
    printf '%s\n' "$_RUNTIME_ALPINE_LIB_DIR/../guest"
  fi
}

_runtime_alpine_guest_lock_get() {
  awk -F= -v key="$2" '$1 == key { sub(/^[^=]*=/, ""); print; exit }' "$1"
}

# runtime_alpine_unpack_guest <home> — 0 = the shipped guest is now the current cache; 2 = this
# install ships no guest (a source checkout: anylinuxfs's network first boot still works);
# 1 = a shipped guest failed a check (fails closed: never a silent network fallback). Unpacks as
# the user into a temp dir in the profile folder, checks it like anylinuxfs would, then renames
# it into place (same volume, atomic). Nothing is left behind on failure.
runtime_alpine_unpack_guest() {
  local home="$1" dir archive lock want_sum want_version sum profile base tmp
  dir="$(runtime_alpine_guest_dir)"
  archive="$dir/guest.tar.zst"
  lock="$dir/guest.lock"
  if [[ ! -e "$archive" && ! -e "$lock" ]]; then
    return 2
  fi
  if [[ ! -f "$archive" || -L "$archive" || ! -f "$lock" || -L "$lock" ]]; then
    echo "mount: FATAL — the bundled guest is incomplete (reinstall ntfsmac)" >&2
    return 1
  fi
  want_sum="$(_runtime_alpine_guest_lock_get "$lock" GUEST_ARCHIVE_SHA256)"
  want_version="$(_runtime_alpine_guest_lock_get "$lock" GUEST_RUNTIME_VERSION)"
  if [[ "$want_version" != "$ALPINE_RUNTIME_VERSION" ]]; then
    echo "mount: FATAL — the bundled guest was built for a different ntfsmac runtime (reinstall ntfsmac)" >&2
    return 1
  fi
  sum="$(shasum -a 256 "$archive" 2>/dev/null | cut -d' ' -f1)"
  if [[ ! "$want_sum" =~ ^[0-9a-f]{64}$ || "$sum" != "$want_sum" ]]; then
    echo "mount: FATAL — the bundled guest does not match its recorded sha256 (reinstall ntfsmac)" >&2
    return 1
  fi

  profile="$(runtime_alpine_profile_dir "$home")"
  base="$(runtime_alpine_cache_path "$home")"
  if [[ -e "$base" || -L "$base" ]]; then
    echo "mount: FATAL — refusing to unpack the bundled guest over an existing cache" >&2
    return 1
  fi
  tmp="$(_runtime_alpine_as_owner "$home" /usr/bin/mktemp -d "$profile/.unpack-XXXXXX")" || return 1
  if _runtime_alpine_as_owner "$home" /usr/bin/tar -x --xattrs -f "$archive" -C "$tmp" \
      && [[ "$(runtime_alpine_dir_state "$tmp")" == initialized ]] \
      && _runtime_alpine_as_owner "$home" /bin/mv "$tmp" "$base"; then
    return 0
  fi
  _runtime_alpine_as_owner "$home" /bin/rm -rf -- "$tmp" || true
  echo "mount: FATAL — the bundled guest could not be unpacked into a complete guest (reinstall ntfsmac)" >&2
  return 1
}

# Prepares only the application-owned cache immediately before a mount. An incompatible cache is
# moved aside, never overwritten; superseded caches are removed only once the current one is verified
# complete and no VM runs (runtime_alpine_cleanup_superseded). New/legacy caches are left untouched until anylinuxfs performs the related mount
# initialization, so merely installing, diagnosing, or opening Settings never forces a download.
runtime_alpine_prepare_cache() {
  local runtime_home="${1:-}" state base
  if [[ -z "$runtime_home" ]]; then
    runtime_home="$(runtime_alpine_resolve_home)"
  fi
  runtime_alpine_use_dirs "$runtime_home" || return 1
  runtime_alpine_copy_legacy_settings "$runtime_home" || true
  state="$(runtime_alpine_cache_state "$runtime_home")" || return 1
  base="$(runtime_alpine_cache_path "$runtime_home")"

  case "$state" in
    initialized)
      echo "mount: reusing pinned Alpine runtime ${ALPINE_RUNTIME_TAG} (${ALPINE_RUNTIME_DIGEST})" >&2
      runtime_alpine_cleanup_superseded "$runtime_home" || true
      runtime_alpine_remove_legacy "$runtime_home" || true
      ;;
    not_initialized|migration_available|mismatch|incomplete|invalid)
      if [[ "$state" == mismatch || "$state" == incomplete || "$state" == invalid ]]; then
        runtime_alpine_preserve_cache "$base" || return 1
      fi
      local unpack=0
      runtime_alpine_unpack_guest "$runtime_home" || unpack=$?
      case "$unpack" in
        0)
          echo "mount: set up the bundled guest (Alpine ${ALPINE_RUNTIME_TAG}, offline)" >&2
          runtime_alpine_cleanup_superseded "$runtime_home" || true
          runtime_alpine_remove_legacy "$runtime_home" || true
          ;;
        2)
          # No guest shipped with this tree (source checkout): anylinuxfs's own first boot.
          case "$state" in
            not_initialized)
              echo "mount: first run — downloading and initializing pinned Alpine ${ALPINE_RUNTIME_TAG} (one-time, ~1-2 min)..." >&2
              ;;
            migration_available)
              echo "mount: ntfsmac's guest runtime is missing — downloading and setting up pinned Alpine ${ALPINE_RUNTIME_TAG} (one-time, ~1-2 min); the old ~/.anylinuxfs cache is removed once it works" >&2
              ;;
            *)
              echo "mount: initializing pinned Alpine ${ALPINE_RUNTIME_TAG}; interrupted runs can be retried without touching preserved caches" >&2
              ;;
          esac
          ;;
        *) return 1 ;;
      esac
      ;;
    *)
      echo "mount: FATAL — unknown Alpine runtime cache state" >&2
      return 1
      ;;
  esac
}

runtime_alpine_detect_system_proxy() {
  local scutil_out http_en http_host http_port
  scutil_out="$(scutil --proxy 2>/dev/null || true)"
  [[ -z "$scutil_out" ]] && return 1

  http_en="$(echo "$scutil_out" | awk '/HTTPEnable :/ {print $3}')"
  if [[ "$http_en" == "1" ]]; then
    http_host="$(echo "$scutil_out" | awk '/HTTPProxy :/ {print $3}')"
    http_port="$(echo "$scutil_out" | awk '/HTTPPort :/ {print $3}')"
    if [[ -n "$http_host" && -n "$http_port" ]]; then
      printf 'http://%s:%s\n' "$http_host" "$http_port"
      return 0
    fi
  fi

  local https_en https_host https_port
  https_en="$(echo "$scutil_out" | awk '/HTTPSEnable :/ {print $3}')"
  if [[ "$https_en" == "1" ]]; then
    https_host="$(echo "$scutil_out" | awk '/HTTPSProxy :/ {print $3}')"
    https_port="$(echo "$scutil_out" | awk '/HTTPSPort :/ {print $3}')"
    if [[ -n "$https_host" && -n "$https_port" ]]; then
      printf 'http://%s:%s\n' "$https_host" "$https_port"
      return 0
    fi
  fi

  local socks_en socks_host socks_port
  socks_en="$(echo "$scutil_out" | awk '/SOCKSEnable :/ {print $3}')"
  if [[ "$socks_en" == "1" ]]; then
    socks_host="$(echo "$scutil_out" | awk '/SOCKSProxy :/ {print $3}')"
    socks_port="$(echo "$scutil_out" | awk '/SOCKSPort :/ {print $3}')"
    if [[ -n "$socks_host" && -n "$socks_port" ]]; then
      printf 'socks5://%s:%s\n' "$socks_host" "$socks_port"
      return 0
    fi
  fi

  return 1
}

runtime_alpine_read_config_proxy() {
  local runtime_home="${1:-}" config_file
  if [[ -z "$runtime_home" ]]; then
    runtime_home="$(runtime_alpine_resolve_home)"
  fi
  config_file="$(runtime_alpine_profile_dir "$runtime_home")/config.toml"
  if [[ -f "$config_file" ]]; then
    awk -F'=' '
      /^\[network\]/ { in_net=1; in_alp=0; next }
      /^\[alpine\]/ { in_alp=1; in_net=0; next }
      /^\[/ { in_net=0; in_alp=0; next }
      (in_net || in_alp) && /^[[:space:]]*proxy[[:space:]]*=/ {
        val = $2
        gsub(/^[[:space:]]*["\047]|["\047][[:space:]]*$/, "", val)
        print val
        exit
      }
    ' "$config_file"
  fi
}

runtime_alpine_sanitize_proxy() {
  local url="${1:-}"
  if [[ "$url" =~ ^([a-zA-Z0-9]+://)([^:]+):(.*)@([^@]+)$ ]]; then
    printf '%s%s:***@%s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[4]}"
  else
    printf '%s\n' "$url"
  fi
}

# Resolves proxy URL with fallback: NTFSMAC_PROXY/HTTP_PROXY env -> config.toml -> scutil system proxy
runtime_alpine_resolve_proxy() {
  local runtime_home="${1:-}"

  if [[ -n "${NTFSMAC_PROXY:-}" ]]; then
    printf '%s\n' "$NTFSMAC_PROXY"
    return 0
  fi
  local var
  for var in HTTP_PROXY HTTPS_PROXY ALL_PROXY http_proxy https_proxy all_proxy; do
    if [[ -n "${!var:-}" ]]; then
      printf '%s\n' "${!var}"
      return 0
    fi
  done

  local cfg_proxy
  cfg_proxy="$(runtime_alpine_read_config_proxy "$runtime_home")"
  if [[ -n "$cfg_proxy" ]]; then
    printf '%s\n' "$cfg_proxy"
    return 0
  fi

  if [[ "${NTFSMAC_DISABLE_SYSTEM_PROXY:-}" != "1" ]]; then
    local sys_proxy
    sys_proxy="$(runtime_alpine_detect_system_proxy || true)"
    if [[ -n "$sys_proxy" ]]; then
      printf '%s\n' "$sys_proxy"
      return 0
    fi
  fi

  return 1
}

# Reports proxy source: "environment", "config", "system", or "none"
runtime_alpine_proxy_source() {
  local runtime_home="${1:-}"

  if [[ -n "${NTFSMAC_PROXY:-}" ]]; then
    printf 'environment\n'
    return 0
  fi
  local var
  for var in HTTP_PROXY HTTPS_PROXY ALL_PROXY http_proxy https_proxy all_proxy; do
    if [[ -n "${!var:-}" ]]; then
      printf 'environment\n'
      return 0
    fi
  done

  local cfg_proxy
  cfg_proxy="$(runtime_alpine_read_config_proxy "$runtime_home")"
  if [[ -n "$cfg_proxy" ]]; then
    printf 'config\n'
    return 0
  fi

  if [[ "${NTFSMAC_DISABLE_SYSTEM_PROXY:-}" != "1" ]]; then
    local sys_proxy
    sys_proxy="$(runtime_alpine_detect_system_proxy || true)"
    if [[ -n "$sys_proxy" ]]; then
      printf 'system\n'
      return 0
    fi
  fi

  printf 'none\n'
  return 0
}
