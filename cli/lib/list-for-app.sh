#!/bin/bash
# list-for-app.sh --prepare|--microsoft|--linux — the helper's drive listing for the GUI
# (HelperService.listDrives). --prepare only readies the guest, so the helper can give that and
# each listing their own time limit.
#
# Lists through the same guest a GUI mount uses: the user's ~/Library/Application Support/ntfsmac-app,
# prepared offline from the bundled guest first when it isn't ready (runtime_alpine_prepare_cache,
# the mount path's own step). anylinuxfs sets its guest up as the user (it drops to SUDO_UID), so a
# root-owned state folder fails with "permission denied" and nothing would ever list.
# Setup messages go to stderr; stdout is anylinuxfs's list output only.
set -u

usage() {
  echo "list-for-app: usage: list-for-app.sh --prepare|--microsoft|--linux" >&2
  exit 2
}
[[ $# -eq 1 ]] || usage
case "$1" in
  --prepare|--microsoft|--linux) ;;
  *) usage ;;
esac

LIST_FOR_APP_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &>/dev/null && pwd)
# shellcheck source=list-drives.sh
source "$LIST_FOR_APP_DIR/list-drives.sh"

load_runtime_alpine_contract_for_list || {
  echo "list-for-app: the runtime's guest settings are missing (reinstall ntfsmac)" >&2
  exit 1
}
home="$(runtime_alpine_resolve_home)"
if [[ "$(runtime_alpine_cache_state "$home" 2>/dev/null)" != initialized ]]; then
  runtime_alpine_prepare_cache "$home" >&2 || exit 1
fi
runtime_alpine_use_dirs "$home" || exit 1
[[ "$1" == --prepare ]] && exit 0

# As root, only the install tree's own anylinuxfs: no environment override picks the binary.
if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
  anylinuxfs="$(resolve_vendor_bin anylinuxfs || true)"
else
  anylinuxfs="$ANYLINUXFS_BIN"
fi
[[ -n "$anylinuxfs" && -x "$anylinuxfs" ]] || {
  echo "list-for-app: anylinuxfs not found (reinstall ntfsmac)" >&2
  exit 1
}
HOME="$home" exec "$anylinuxfs" list "$1"
