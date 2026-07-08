#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

require_command pct
require_command curl
require_command jq
require_github_repo_config
ensure_state_dirs

now="$(date +%s)"

cleanup_stale_state_files() {
  local state vmid runner_name started_at age pid runner_id
  while IFS= read -r state; do
    [[ -n "${state}" ]] || continue
    vmid="$(state_get "${state}" VMID)"
    runner_name="$(state_get "${state}" RUNNER_NAME)"
    started_at="$(state_get "${state}" STARTED_AT_EPOCH)"
    [[ -n "${started_at}" ]] || started_at=0
    age=$(( now - started_at ))

    if [[ -z "${vmid}" ]] || ! pct_exists "${vmid}"; then
      log "Cleaning state without existing LXC: ${state}"
      delete_runner_registration_by_name "${runner_name}"
      rm -f -- "${state}"
      continue
    fi

    if ! pct_running "${vmid}"; then
      log "Cleaning stopped runner LXC ${runner_name} (${vmid})"
      cleanup_runner "${state}"
      continue
    fi

    runner_id="$(runner_id_by_name "${runner_name}" || true)"
    if [[ -z "${runner_id}" && "${runner_id}" != "null" && "${age}" -gt "${RUNNER_OFFLINE_GRACE_SECONDS}" ]]; then
      log "Cleaning runner ${runner_name} (${vmid}) without GitHub registration after ${age}s"
      cleanup_runner "${state}"
      continue
    fi

    pid="$(pct exec "${vmid}" -- bash -lc 'cat /tmp/gha-runner.pid 2>/dev/null || true' 2>/dev/null || true)"
    if (( age > RUNNER_TIMEOUT_SECONDS )); then
      log "Cleaning timed-out runner ${runner_name} (${vmid})"
      cleanup_runner "${state}"
    elif [[ -n "${pid}" ]] && ! pct exec "${vmid}" -- bash -lc "test -d /proc/${pid}" >/dev/null 2>&1; then
      log "Cleaning completed runner ${runner_name} (${vmid})"
      cleanup_runner "${state}"
    fi
  done < <(active_state_files)
}

cleanup_orphan_lxc() {
  local vmid name state_found
  pct list | awk -v prefix="${RUNNER_NAME_PREFIX}-" 'NR > 1 && $3 ~ "^" prefix {print $1 " " $3}' | while read -r vmid name; do
    state_found=0
    if [[ -f "$(runner_state_file "${name}")" ]]; then
      state_found=1
    fi
    if [[ "${state_found}" -eq 0 ]]; then
      log "Destroying orphan LXC ${name} (${vmid})"
      delete_runner_registration_by_name "${name}"
      destroy_lxc "${vmid}"
    fi
  done
}

cleanup_stale_github_runners() {
  local runners runner_id runner_name status has_label has_lxc state started_at age
  runners="$(github_api GET "$(repo_api_path '/actions/runners?per_page=100')")"
  jq -r --arg prefix "${RUNNER_NAME_PREFIX}-" '.runners[]? | @base64' <<<"${runners}" | while read -r encoded; do
    runner_id="$(printf '%s' "${encoded}" | base64 -d | jq -r '.id')"
    runner_name="$(printf '%s' "${encoded}" | base64 -d | jq -r '.name')"
    status="$(printf '%s' "${encoded}" | base64 -d | jq -r '.status')"
    has_label="$(printf '%s' "${encoded}" | base64 -d | jq -r --arg label "${RUNNER_EPHEMERAL_LABEL}" '[.labels[]?.name] | index($label) != null')"
    has_lxc=0
    if pct list | awk 'NR > 1 {print $3}' | grep -qx "${runner_name}"; then
      has_lxc=1
    fi
    if [[ "${runner_name}" != "${RUNNER_NAME_PREFIX}-"* && "${has_label}" != "true" ]]; then
      continue
    fi

    state="$(runner_state_file "${runner_name}")"
    if [[ "${status}" == "offline" && -f "${state}" ]]; then
      started_at="$(state_get "${state}" STARTED_AT_EPOCH)"
      [[ -n "${started_at}" ]] || started_at=0
      age=$(( now - started_at ))
      if (( age > RUNNER_OFFLINE_GRACE_SECONDS )); then
        log "Cleaning offline runner ${runner_name} after ${age}s (${runner_id})"
        cleanup_runner "${state}"
      fi
      continue
    fi

    if [[ "${status}" == "offline" || "${has_lxc}" -eq 0 ]]; then
        log "Deleting stale GitHub runner ${runner_name} (${runner_id})"
        github_api DELETE "$(repo_api_path "/actions/runners/${runner_id}")" >/dev/null || true
    fi
  done
}

cleanup_stale_state_files
cleanup_orphan_lxc
cleanup_stale_github_runners
