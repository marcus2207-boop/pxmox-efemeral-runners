#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

require_command flock
require_command curl
require_command jq
require_github_repo_config
ensure_state_dirs
ensure_global_state_dir

queued_matching_jobs() {
  local runs run_ids run_id jobs status label total seen_file
  local total=0
  local seen_file
  seen_file="$(mktemp)"
  trap 'rm -f "${seen_file}"' RETURN
  label="$(job_target_label)"

  for status in queued in_progress; do
    runs="$(github_api GET "$(repo_api_path "/actions/runs?status=${status}&per_page=50")")"
    run_ids="$(jq -r '.workflow_runs[]?.id' <<<"${runs}")"
    while IFS= read -r run_id; do
      [[ -n "${run_id}" ]] || continue
      if grep -qx "${run_id}" "${seen_file}"; then
        continue
      fi
      printf '%s\n' "${run_id}" >>"${seen_file}"
      jobs="$(github_api GET "$(repo_api_path "/actions/runs/${run_id}/jobs?filter=latest&per_page=100")")"
      if [[ -n "${label}" ]]; then
        total=$(( total + $(jq --arg label "${label}" '[.jobs[]? | select(.status == "queued") | select((.labels // []) | index("self-hosted")) | select((.labels // []) | index($label))] | length' <<<"${jobs}") ))
      else
        total=$(( total + $(jq '[.jobs[]? | select(.status == "queued") | select((.labels // []) | index("self-hosted"))] | length' <<<"${jobs}") ))
      fi
    done <<<"${run_ids}"
  done
  printf '%s\n' "${total}"
}

(
  # Per-profile lock — prevents two instances of THIS profile's poller from
  # running at the same time (e.g. if a previous run is still in progress
  # when the timer fires again).
  flock -n 9 || {
    log "Another poller instance is already running for profile ${GITHUB_REPO}"
    exit 0
  }

  if ! poll_interval_elapsed; then
    log "Poll interval not elapsed yet; skipping this timer tick"
    exit 0
  fi
  record_poll_epoch

  "${SCRIPT_DIR}/cleanup-stale-runners.sh"

  # Global lock — serialises the spawn decision across ALL profiles on this
  # host.  Without this lock, two profile pollers could fire within the same
  # timer window, both observe free global capacity, and both spawn — pushing
  # the total above GLOBAL_MAX_RUNNERS.
  (
    flock -w 30 10 || {
      log "Timed out waiting for global capacity evaluation lock"
      exit 0
    }

    active_global="$(count_all_active_runners)"
    if (( active_global >= GLOBAL_MAX_RUNNERS )); then
      log "Global runner limit reached (${active_global}/${GLOBAL_MAX_RUNNERS}); nothing to do"
      exit 0
    fi

    queued="$(queued_matching_jobs)"
    if (( queued <= 0 )); then
      log "No queued matching self-hosted jobs for ${GITHUB_REPO}"
      exit 0
    fi

    slots=$(( GLOBAL_MAX_RUNNERS - active_global ))
    to_spawn="${queued}"
    if (( to_spawn > slots )); then
      to_spawn="${slots}"
    fi

    log "Queued jobs: ${queued}; active global: ${active_global}/${GLOBAL_MAX_RUNNERS}; spawning: ${to_spawn} for ${GITHUB_REPO}"
    "${SCRIPT_DIR}/spawn-runner.sh" --count "${to_spawn}" --no-wait 10>&- 9>&-
  ) 10>"${GLOBAL_LOCK_FILE}"
) 9>"${LOCK_FILE}"
