#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

usage() {
  cat <<'USAGE'
Usage: watch-runner.sh STATE_FILE

Waits for a single Proxmox LXC runner to finish, copies logs, removes the
GitHub runner registration if it still exists, and destroys the LXC.
USAGE
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" || "$#" -ne 1 ]]; then
  usage
  exit 0
fi

state_file="$1"
if [[ ! -f "${state_file}" ]]; then
  log "State file already gone, watcher exits cleanly: ${state_file}"
  exit 0
fi

vmid="$(state_get "${state_file}" VMID)"
runner_name="$(state_get "${state_file}" RUNNER_NAME)"
started_at="$(state_get "${state_file}" STARTED_AT_EPOCH)"
[[ -n "${vmid}" ]] || die "state file has no VMID: ${state_file}"
[[ -n "${runner_name}" ]] || runner_name="$(basename "${state_file}" .state)"
[[ -n "${started_at}" ]] || started_at="$(date +%s)"

log "Watching ${runner_name} (${vmid})"
while pct_exists "${vmid}"; do
  if ! pct_running "${vmid}"; then
    log "Runner ${runner_name} (${vmid}) is no longer running"
    break
  fi
  pid="$(pct exec "${vmid}" -- bash -lc 'cat /tmp/gha-runner.pid 2>/dev/null || true' 2>/dev/null || true)"
  elapsed=$(( $(date +%s) - started_at ))
  if (( elapsed > RUNNER_TIMEOUT_SECONDS )); then
    log "Runner ${runner_name} exceeded timeout (${RUNNER_TIMEOUT_SECONDS}s)"
    break
  fi
  if [[ -n "${pid}" ]]; then
    if ! pct exec "${vmid}" -- bash -lc "test -d /proc/${pid}" >/dev/null 2>&1; then
      break
    fi
  fi
  sleep 10
done

cleanup_runner "${state_file}"
log "Cleaned ${runner_name}"
