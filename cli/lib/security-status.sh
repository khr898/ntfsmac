#!/bin/bash
# Read-only per-session security status for the privileged helper and `sudo ntfsmac diagnose`.
#
#   security-status.sh diskNsM  — 4 security_* lines for one session (exit 3: no state)
#   security-status.sh          — "session=<disk>" + 4 lines per recorded session
#
# Stored state is re-verified against live PF/route/mount state and may only be downgraded.
# This never writes state and never runs a mutating pfctl/route command.
set -u

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &>/dev/null && pwd)
# shellcheck source=security-transaction.sh
# shellcheck disable=SC1091
source "$SCRIPT_DIR/security-transaction.sh"

security_status_main() {
  local target="${1:-}"
  if [[ -z "$target" ]]; then
    security_status_all
  elif security_valid_session "$target"; then
    security_status_session "$target"
  else
    echo "security-status: expected device identifier (diskN or diskNsM) or no argument" >&2
    return 1
  fi
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  security_status_main "$@"
fi
