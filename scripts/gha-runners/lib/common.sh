#!/usr/bin/env bash

set -euo pipefail

COMMON_LIB_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
GHA_RUNNERS_ROOT="$(cd -- "${COMMON_LIB_DIR}/.." && pwd)"

CONFIG_FILE="${CONFIG_FILE:-/etc/pxmox-ephemeral-runners/default.env}"
if [[ ! -f "${CONFIG_FILE}" && -n "${GITHUB_REPO:-}" ]]; then
  # Auto-detect profile env file from GITHUB_REPO (set by systemd EnvironmentFile)
  _auto_config="/etc/pxmox-ephemeral-runners/${GITHUB_REPO}.env"
  if [[ -f "${_auto_config}" ]]; then
    CONFIG_FILE="${_auto_config}"
  fi
  unset _auto_config
fi
if [[ -f "${CONFIG_FILE}" ]]; then
  # shellcheck source=/dev/null
  source "${CONFIG_FILE}"
fi

GITHUB_OWNER="${GITHUB_OWNER:-}"
GITHUB_REPO="${GITHUB_REPO:-}"
GITHUB_LABELS="${GITHUB_LABELS:-pve-ephemeral}"
JOB_TARGET_LABEL="${JOB_TARGET_LABEL:-}"
RUNNER_EPHEMERAL_LABEL="${RUNNER_EPHEMERAL_LABEL:-pve-ephemeral}"
GITHUB_API_URL="${GITHUB_API_URL:-https://api.github.com}"
GITHUB_TOKEN_FILE="${GITHUB_TOKEN_FILE:-/root/.config/pxmox-ephemeral-runners/github-token}"
GITHUB_RUNNER_GROUP_ID="${GITHUB_RUNNER_GROUP_ID:-1}"
DOCKER_AUTH_CONFIG_FILE="${DOCKER_AUTH_CONFIG_FILE:-/root/.config/pxmox-ephemeral-runners/docker/config.json}"
DOCKER_INSECURE_REGISTRIES="${DOCKER_INSECURE_REGISTRIES:-}"

MAX_RUNNERS="${MAX_RUNNERS:-2}"
POLL_INTERVAL_SECONDS="${POLL_INTERVAL_SECONDS:-60}"
RUNNER_TIMEOUT_SECONDS="${RUNNER_TIMEOUT_SECONDS:-7200}"
RUNNER_OFFLINE_GRACE_SECONDS="${RUNNER_OFFLINE_GRACE_SECONDS:-300}"

# GLOBAL_MAX_RUNNERS is the hard cap on the total number of runner LXC
# containers that may run simultaneously across ALL profiles on this host.
# Each profile's own MAX_RUNNERS still limits how many runners that profile
# can spawn on its own, but neither profile will exceed the global cap.
# Set this to the maximum number of concurrent LXC runners your Proxmox
# host can sustain (RAM, CPU).  Default: 2.
GLOBAL_MAX_RUNNERS="${GLOBAL_MAX_RUNNERS:-2}"

# GLOBAL_LOCK_FILE is shared by all profiles to serialise spawn decisions
# and prevent two concurrent pollers from both reading free capacity and
# both spawning, which would violate GLOBAL_MAX_RUNNERS.
GLOBAL_LOCK_FILE="${GLOBAL_LOCK_FILE:-/var/lib/pxmox-ephemeral-runners/global.lock}"

PROXMOX_TEMPLATE_ID="${PROXMOX_TEMPLATE_ID:-9001}"
PROXMOX_STORAGE="${PROXMOX_STORAGE:-local-lvm}"
PROXMOX_BRIDGE="${PROXMOX_BRIDGE:-vmbr20}"
PROXMOX_NAMESERVER="${PROXMOX_NAMESERVER:-}"
PROXMOX_SEARCHDOMAIN="${PROXMOX_SEARCHDOMAIN:-}"
PROXMOX_KEYCTL="${PROXMOX_KEYCTL:-0}"
PROXMOX_FULL_CLONE="${PROXMOX_FULL_CLONE:-0}"
PROXMOX_STATIC_IP_PREFIX="${PROXMOX_STATIC_IP_PREFIX:-}"
PROXMOX_STATIC_IP_START="${PROXMOX_STATIC_IP_START:-210}"
PROXMOX_STATIC_IP_CIDR="${PROXMOX_STATIC_IP_CIDR:-24}"
PROXMOX_GATEWAY="${PROXMOX_GATEWAY:-}"
PROXMOX_PIP_CACHE_HOST_PATH="${PROXMOX_PIP_CACHE_HOST_PATH:-}"
PROXMOX_PIP_CACHE_CONTAINER_PATH="${PROXMOX_PIP_CACHE_CONTAINER_PATH:-/var/cache/pip}"

RUNNER_CORES="${RUNNER_CORES:-2}"
RUNNER_MEMORY_MB="${RUNNER_MEMORY_MB:-4096}"
RUNNER_DISK_GB="${RUNNER_DISK_GB:-16}"
RUNNER_ARCH="${RUNNER_ARCH:-x64}"
ACTIONS_RUNNER_VERSION="${ACTIONS_RUNNER_VERSION:-2.334.0}"
PYTHON_TOOLCACHE_VERSION="${PYTHON_TOOLCACHE_VERSION:-3.14.6}"
NODE_TOOLCACHE_VERSION="${NODE_TOOLCACHE_VERSION:-22.17.0}"

STATE_DIR="${STATE_DIR:-/var/lib/pxmox-ephemeral-runners}"
LOG_DIR="${LOG_DIR:-/var/log/pxmox-ephemeral-runners}"
LOCK_FILE="${LOCK_FILE:-${STATE_DIR}/poll.lock}"
LAST_POLL_EPOCH_FILE="${LAST_POLL_EPOCH_FILE:-${STATE_DIR}/last-poll.epoch}"
WATCHER_LOG_FILE="${WATCHER_LOG_FILE:-${LOG_DIR}/watchers.log}"

RUNNER_NAME_PREFIX="${RUNNER_NAME_PREFIX:-gha-runner}"
REPO_URL="https://github.com/${GITHUB_OWNER}/${GITHUB_REPO}"

log() {
  printf '[%s] %s\n' "$(date -Is)" "$*" >&2
}

die() {
  log "ERROR: $*"
  exit 1
}

require_command() {
  command -v "$1" >/dev/null 2>&1 || die "missing required command: $1"
}

require_config_value() {
  local name="$1"
  local value="${!name:-}"
  [[ -n "${value}" ]] || die "missing required config: ${name}"
}

require_github_repo_config() {
  require_config_value GITHUB_OWNER
  require_config_value GITHUB_REPO
}

ensure_state_dirs() {
  install -d -m 0700 "${STATE_DIR}" "${LOG_DIR}"
}

# ensure_global_state_dir creates the root state directory that is shared
# across all profiles (parent of GLOBAL_LOCK_FILE).
ensure_global_state_dir() {
  install -d -m 0700 /var/lib/pxmox-ephemeral-runners
}

# count_all_active_runners counts every running LXC in the runner VMID
# range (2000-2999) regardless of profile or name prefix.  This is the
# canonical way to enforce a host-wide runner limit across multiple
# profiles — it does not depend on state files that may be stale.
count_all_active_runners() {
  pct list 2>/dev/null \
    | awk 'NR>1 && $1>=2000 && $1<=2999 && $2=="running" {count++} END {print count+0}'
}

record_poll_epoch() {
  ensure_state_dirs
  printf '%s\n' "$(date +%s)" >"${LAST_POLL_EPOCH_FILE}"
}

poll_interval_elapsed() {
  local now last
  now="$(date +%s)"
  if [[ ! -f "${LAST_POLL_EPOCH_FILE}" ]]; then
    return 0
  fi
  last="$(tr -d '\r\n' <"${LAST_POLL_EPOCH_FILE}" 2>/dev/null || true)"
  [[ "${last}" =~ ^[0-9]+$ ]] || return 0
  (( now - last >= POLL_INTERVAL_SECONDS ))
}

github_token() {
  [[ -r "${GITHUB_TOKEN_FILE}" ]] || die "GitHub token file is not readable: ${GITHUB_TOKEN_FILE}"
  tr -d '\r\n' <"${GITHUB_TOKEN_FILE}"
}

github_api() {
  local method="$1"
  local path="$2"
  local body="${3:-}"
  local token
  token="$(github_token)"

  if [[ -n "${body}" ]]; then
    curl --fail-with-body --silent --show-error \
      --request "${method}" \
      --url "${GITHUB_API_URL}${path}" \
      --header "Accept: application/vnd.github+json" \
      --header "Authorization: Bearer ${token}" \
      --header "X-GitHub-Api-Version: 2022-11-28" \
      --header "Content-Type: application/json" \
      --data "${body}"
  else
    curl --fail-with-body --silent --show-error \
      --request "${method}" \
      --url "${GITHUB_API_URL}${path}" \
      --header "Accept: application/vnd.github+json" \
      --header "Authorization: Bearer ${token}" \
      --header "X-GitHub-Api-Version: 2022-11-28"
  fi
}

repo_api_path() {
  require_github_repo_config
  printf '/repos/%s/%s%s' "${GITHUB_OWNER}" "${GITHUB_REPO}" "$1"
}

# org_api_path builds an organisation-level API path.
# Runner registration, listing, and deletion are all organisation-scoped so
# that a single runner pool can serve multiple repositories via runner groups
# and label routing.
org_api_path() {
  [[ -n "${GITHUB_OWNER}" ]] || die "missing required config: GITHUB_OWNER"
  printf '/orgs/%s%s' "${GITHUB_OWNER}" "$1"
}

json_string_array_from_csv() {
  local csv="$1"
  local first=1
  local item
  printf '['
  IFS=',' read -ra items <<<"${csv}"
  for item in "${items[@]}"; do
    item="${item//[[:space:]]/}"
    [[ -n "${item}" ]] || continue
    if [[ "${first}" -eq 0 ]]; then
      printf ','
    fi
    jq -Rn --arg value "${item}" '$value'
    first=0
  done
  printf ']'
}

first_csv_item() {
  local csv="$1"
  local item
  IFS=',' read -ra items <<<"${csv}"
  for item in "${items[@]}"; do
    item="${item//[[:space:]]/}"
    if [[ -n "${item}" ]]; then
      printf '%s\n' "${item}"
      return 0
    fi
  done
  return 1
}

job_target_label() {
  if [[ -n "${JOB_TARGET_LABEL}" ]]; then
    printf '%s\n' "${JOB_TARGET_LABEL}"
    return 0
  fi
  first_csv_item "${GITHUB_LABELS}" || true
}

active_state_files() {
  ensure_state_dirs
  find "${STATE_DIR}" -maxdepth 1 -type f -name "${RUNNER_NAME_PREFIX}-*.state" -print 2>/dev/null || true
}

state_get() {
  local file="$1"
  local key="$2"
  awk -F= -v key="${key}" '$1 == key {print substr($0, length(key) + 2)}' "${file}" 2>/dev/null || true
}

pct_exists() {
  local vmid="$1"
  pct status "${vmid}" >/dev/null 2>&1
}

pct_running() {
  local vmid="$1"
  pct status "${vmid}" 2>/dev/null | grep -q 'status: running'
}

count_active_runners() {
  local count=0
  local state vmid
  while IFS= read -r state; do
    [[ -n "${state}" ]] || continue
    vmid="$(state_get "${state}" VMID)"
    if [[ -n "${vmid}" ]] && pct_running "${vmid}"; then
      count=$((count + 1))
    fi
  done < <(active_state_files)
  printf '%s\n' "${count}"
}

next_vmid() {
  local candidate
  for candidate in $(seq 2000 2999); do
    if ! pct status "${candidate}" >/dev/null 2>&1; then
      printf '%s\n' "${candidate}"
      return 0
    fi
  done
  die "no free VMID in range 2000-2999"
}

runner_net0_config() {
  local vmid="$1"
  local host_octet
  if [[ -z "${PROXMOX_STATIC_IP_PREFIX}" ]]; then
    printf 'name=eth0,bridge=%s,ip=dhcp\n' "${PROXMOX_BRIDGE}"
    return 0
  fi

  [[ -n "${PROXMOX_GATEWAY}" ]] || die "PROXMOX_GATEWAY is required when PROXMOX_STATIC_IP_PREFIX is set"
  host_octet=$(( PROXMOX_STATIC_IP_START + vmid - 2000 ))
  if (( host_octet < 2 || host_octet > 254 )); then
    die "static IP host octet out of range for VMID ${vmid}: ${host_octet}"
  fi
  printf 'name=eth0,bridge=%s,ip=%s.%s/%s,gw=%s\n' \
    "${PROXMOX_BRIDGE}" \
    "${PROXMOX_STATIC_IP_PREFIX}" \
    "${host_octet}" \
    "${PROXMOX_STATIC_IP_CIDR}" \
    "${PROXMOX_GATEWAY}"
}

runner_random_suffix() {
  od -An -N4 -tx1 /dev/urandom | tr -d ' \n' | cut -c1-6
}

runner_state_file() {
  local runner_name="$1"
  printf '%s/%s.state\n' "${STATE_DIR}" "${runner_name}"
}

is_valid_state_file_path() {
  local state_file="$1"
  [[ -n "${state_file}" ]] || return 1
  [[ "${state_file}" == "${STATE_DIR}/"* ]] || return 1
  [[ "${state_file}" == *.state ]] || return 1
}

write_state() {
  local file="$1"
  shift
  umask 077
  : >"${file}"
  while [[ "$#" -gt 0 ]]; do
    printf '%s=%s\n' "$1" "$2" >>"${file}"
    shift 2
  done
}

runner_id_by_name() {
  local runner_name="$1"
  github_api GET "$(repo_api_path '/actions/runners?per_page=100')" \
    | jq -r --arg name "${runner_name}" '.runners[]? | select(.name == $name) | .id' \
    | head -n 1
}

delete_runner_registration_by_name() {
  local runner_name="$1"
  local runner_id
  runner_id="$(runner_id_by_name "${runner_name}" || true)"
  if [[ -n "${runner_id}" && "${runner_id}" != "null" ]]; then
    log "Deleting GitHub runner registration ${runner_name} (${runner_id})"
    github_api DELETE "$(repo_api_path "/actions/runners/${runner_id}")" >/dev/null || true
  fi
}

destroy_lxc() {
  local vmid="$1"
  if pct_exists "${vmid}"; then
    if pct_running "${vmid}"; then
      pct stop "${vmid}" || pct shutdown "${vmid}" --forceStop 1 --timeout 30 || true
    fi
    pct destroy "${vmid}" --purge || pct destroy "${vmid}" || true
  fi
}

copy_runner_logs() {
  local vmid="$1"
  local runner_name="$2"
  local dest="${LOG_DIR}/${runner_name}.log"
  if pct_exists "${vmid}"; then
    pct pull "${vmid}" /opt/actions-runner/_diag/runner-host.log "${dest}" >/dev/null 2>&1 || true
    if [[ ! -s "${dest}" ]]; then
      pct exec "${vmid}" -- bash -lc 'test -d /opt/actions-runner/_diag && tar -C /opt/actions-runner/_diag -czf - .' >"${LOG_DIR}/${runner_name}-diag.tar.gz" 2>/dev/null || true
    fi
  fi
}

cleanup_runner() {
  local state_file="$1"
  local vmid runner_name
  vmid="$(state_get "${state_file}" VMID)"
  runner_name="$(state_get "${state_file}" RUNNER_NAME)"
  [[ -n "${runner_name}" ]] || runner_name="$(basename "${state_file}" .state)"

  if [[ -n "${vmid}" ]]; then
    copy_runner_logs "${vmid}" "${runner_name}"
  fi
  delete_runner_registration_by_name "${runner_name}"
  if [[ -n "${vmid}" ]]; then
    destroy_lxc "${vmid}"
  fi
  rm -f -- "${state_file}"
}
