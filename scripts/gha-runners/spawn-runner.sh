#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

COUNT=1
WAIT_FOR_COMPLETION=1
RUNNER_MODE="${RUNNER_MODE:-jit}"

usage() {
  cat <<'USAGE'
Usage: spawn-runner.sh [--count N] [--no-wait] [--mode jit|registration]

Creates up to MAX_RUNNERS ephemeral Proxmox LXC GitHub Actions runners.
Default behavior waits until spawned runners finish and are destroyed.
USAGE
}

while [[ "$#" -gt 0 ]]; do
  case "$1" in
    --count)
      COUNT="$2"
      shift 2
      ;;
    --no-wait)
      WAIT_FOR_COMPLETION=0
      shift
      ;;
    --mode)
      RUNNER_MODE="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      die "unknown argument: $1"
      ;;
  esac
done

require_command pct
require_command curl
require_command jq
require_github_repo_config
ensure_state_dirs

[[ "${COUNT}" =~ ^[0-9]+$ ]] || die "--count must be numeric"
if (( COUNT > MAX_RUNNERS )); then
  COUNT="${MAX_RUNNERS}"
fi

install_docker_auth_config() {
  local vmid="$1"

  if [[ ! -r "${DOCKER_AUTH_CONFIG_FILE}" ]]; then
    return 0
  fi

  log "Installing Docker auth config into LXC ${vmid}"
  pct exec "${vmid}" -- install -d -m 0700 -o runner -g runner /home/runner/.docker
  pct push "${vmid}" "${DOCKER_AUTH_CONFIG_FILE}" /home/runner/.docker/config.json --perms 0600
  pct exec "${vmid}" -- chown runner:runner /home/runner/.docker/config.json
}

configure_docker_insecure_registries() {
  local vmid="$1"

  if [[ -z "${DOCKER_INSECURE_REGISTRIES}" ]]; then
    return 0
  fi

  log "Configuring Docker insecure registries in LXC ${vmid}: ${DOCKER_INSECURE_REGISTRIES}"
  pct exec "${vmid}" -- env "DOCKER_INSECURE_REGISTRIES=${DOCKER_INSECURE_REGISTRIES}" bash -lc '
    set -euo pipefail
    install -d -m 0755 /etc/docker
    tmp="$(mktemp)"
    if [[ -s /etc/docker/daemon.json ]]; then
      cp /etc/docker/daemon.json "${tmp}"
    else
      printf "{}" >"${tmp}"
    fi
    jq --arg registries "${DOCKER_INSECURE_REGISTRIES}" \
      '"'"'."insecure-registries" = ($registries | split(",") | map(gsub("^\\s+|\\s+$"; "")) | map(select(length > 0)))'"'"' \
      "${tmp}" >/etc/docker/daemon.json
    rm -f "${tmp}"
    systemctl restart docker
    for _ in $(seq 1 30); do
      if docker info >/dev/null 2>&1; then
        exit 0
      fi
      sleep 1
    done
    docker info >/dev/null
  '
}

configure_pip_cache_mount() {
  local vmid="$1"

  if [[ -z "${PROXMOX_PIP_CACHE_HOST_PATH}" ]]; then
    return 0
  fi

  log "Adding pip cache bind mount to LXC ${vmid}: ${PROXMOX_PIP_CACHE_HOST_PATH} -> ${PROXMOX_PIP_CACHE_CONTAINER_PATH}"
  pct set "${vmid}" -mp0 "${PROXMOX_PIP_CACHE_HOST_PATH},mp=${PROXMOX_PIP_CACHE_CONTAINER_PATH}" >&2
}

start_runner_process() {
  local vmid="$1"
  local runner_name="$2"
  local command_file="/root/start-${runner_name}.sh"
  local custom_labels="${GITHUB_LABELS}"
  local jit_labels="self-hosted,Linux,X64,${GITHUB_LABELS}"
  local payload response encoded registration_token

  if [[ "${RUNNER_MODE}" == "jit" ]]; then
    payload="$(jq -n \
      --arg name "${runner_name}" \
      --argjson runner_group_id "${GITHUB_RUNNER_GROUP_ID}" \
      --argjson labels "$(json_string_array_from_csv "${jit_labels}")" \
      '{name: $name, runner_group_id: $runner_group_id, labels: $labels, work_folder: "_work"}')"
    response="$(github_api POST "$(repo_api_path '/actions/runners/generate-jitconfig')" "${payload}")"
    encoded="$(jq -r '.encoded_jit_config' <<<"${response}")"
    [[ -n "${encoded}" && "${encoded}" != "null" ]] || die "GitHub JIT config response did not contain encoded_jit_config"
    pct exec "${vmid}" -- bash -lc "cat > '${command_file}' <<'RUNNER_EOF'
#!/usr/bin/env bash
set -euo pipefail
install -d -o runner -g runner /opt/actions-runner/_diag /opt/actions-runner/_work
cd /opt/actions-runner
runuser -u runner -- bash -lc 'export RUNNER_TOOL_CACHE=/opt/hostedtoolcache AGENT_TOOLSDIRECTORY=/opt/hostedtoolcache; ./run.sh --jitconfig ${encoded} > /opt/actions-runner/_diag/runner-host.log 2>&1 & echo \$! > /tmp/gha-runner.pid'
RUNNER_EOF
chmod 0700 '${command_file}'
bash '${command_file}'
rm -f '${command_file}'"
  elif [[ "${RUNNER_MODE}" == "registration" ]]; then
    response="$(github_api POST "$(repo_api_path '/actions/runners/registration-token')" '{}')"
    registration_token="$(jq -r '.token' <<<"${response}")"
    [[ -n "${registration_token}" && "${registration_token}" != "null" ]] || die "GitHub registration token response did not contain token"
    pct exec "${vmid}" -- bash -lc "cat > '${command_file}' <<'RUNNER_EOF'
#!/usr/bin/env bash
set -euo pipefail
install -d -o runner -g runner /opt/actions-runner/_diag /opt/actions-runner/_work
cd /opt/actions-runner
runuser -u runner -- ./config.sh --url '${REPO_URL}' --token '${registration_token}' --name '${runner_name}' --labels '${custom_labels}' --work _work --ephemeral --unattended
runuser -u runner -- bash -lc 'export RUNNER_TOOL_CACHE=/opt/hostedtoolcache AGENT_TOOLSDIRECTORY=/opt/hostedtoolcache; ./run.sh > /opt/actions-runner/_diag/runner-host.log 2>&1 & echo \$! > /tmp/gha-runner.pid'
RUNNER_EOF
chmod 0700 '${command_file}'
bash '${command_file}'
rm -f '${command_file}'"
  else
    die "unsupported runner mode: ${RUNNER_MODE}"
  fi
}

spawn_one() {
  local active slots vmid runner_name state_file features net0_config
  active="$(count_active_runners)"
  slots=$(( MAX_RUNNERS - active ))
  if (( slots <= 0 )); then
    log "No free runner slots (${active}/${MAX_RUNNERS} active)"
    return 1
  fi

  vmid="$(next_vmid)"
  runner_name="${RUNNER_NAME_PREFIX}-$(date +%Y%m%d%H%M%S)-$(runner_random_suffix)"
  state_file="$(runner_state_file "${runner_name}")"
  features="nesting=1"
  net0_config="$(runner_net0_config "${vmid}")"
  if [[ "${PROXMOX_KEYCTL}" == "1" ]]; then
    features="${features},keyctl=1"
  fi

  log "Cloning ${runner_name} as LXC ${vmid}"
  if [[ "${PROXMOX_FULL_CLONE}" == "1" ]]; then
    if ! pct clone "${PROXMOX_TEMPLATE_ID}" "${vmid}" --hostname "${runner_name}" --full 1 --storage "${PROXMOX_STORAGE}" >&2; then
      return 1
    fi
  else
    if ! pct clone "${PROXMOX_TEMPLATE_ID}" "${vmid}" --hostname "${runner_name}" --full 0 >&2; then
      return 1
    fi
  fi
  pct_exists "${vmid}" || return 1
  write_state "${state_file}" \
    VMID "${vmid}" \
    RUNNER_NAME "${runner_name}" \
    STARTED_AT_EPOCH "$(date +%s)" \
    STARTED_AT "$(date -Is)" \
    MODE "${RUNNER_MODE}"

  if ! {
    pct set "${vmid}" \
      --cores "${RUNNER_CORES}" \
      --memory "${RUNNER_MEMORY_MB}" \
      --net0 "${net0_config}" \
      --features "${features}" >&2
    configure_pip_cache_mount "${vmid}"
    pct resize "${vmid}" rootfs "${RUNNER_DISK_GB}G" >&2 || true
    [[ -z "${PROXMOX_NAMESERVER}" ]] || pct set "${vmid}" --nameserver "${PROXMOX_NAMESERVER}" >&2
    [[ -z "${PROXMOX_SEARCHDOMAIN}" ]] || pct set "${vmid}" --searchdomain "${PROXMOX_SEARCHDOMAIN}" >&2

    pct start "${vmid}" >&2
    # Wait for the LXC to actually come up — pct start may return before the
    # monitor socket is ready (race condition: "failed to connect to monitor
    # socket: Connection refused").  Give it a few seconds, then verify.
    sleep 3
    if ! pct_running "${vmid}"; then
      log "LXC ${vmid} failed to start (not running after pct start)"
      return 1
    fi
    for _ in $(seq 1 60); do
      if pct exec "${vmid}" -- bash -lc 'systemctl is-active --quiet docker && docker info >/dev/null 2>&1' >/dev/null 2>&1; then
        break
      fi
      sleep 2
    done
    pct exec "${vmid}" -- bash -lc 'systemctl is-active --quiet docker && docker info >/dev/null 2>&1' >/dev/null
    configure_docker_insecure_registries "${vmid}"
    install_docker_auth_config "${vmid}"
    start_runner_process "${vmid}" "${runner_name}"
  }; then
    log "Failed to start ${runner_name}; cleaning partial LXC"
    cleanup_runner "${state_file}"
    return 1
  fi
  printf '%s\n' "${state_file}"
}

start_detached_watcher() {
  local state_file="$1"
  local runner_name unit_name

  is_valid_state_file_path "${state_file}" || die "invalid state file path from spawn_one: ${state_file}"
  [[ -f "${state_file}" ]] || die "state file disappeared before watcher start: ${state_file}"

  runner_name="$(state_get "${state_file}" RUNNER_NAME)"
  [[ -n "${runner_name}" ]] || runner_name="$(basename "${state_file}" .state)"
  unit_name="pve-gha-runner-watch-${runner_name}"

  if command -v systemd-run >/dev/null 2>&1; then
    systemd-run \
      --unit="${unit_name}" \
      --description="Watch ephemeral GitHub Actions runner ${runner_name}" \
      --same-dir \
      --collect \
      --property=Type=simple \
      --property=User=root \
      --property=Group=root \
      --setenv=CONFIG_FILE="${CONFIG_FILE}" \
      --property=StandardOutput=append:${WATCHER_LOG_FILE} \
      --property=StandardError=append:${WATCHER_LOG_FILE} \
      "${SCRIPT_DIR}/watch-runner.sh" "${state_file}" >/dev/null
    return 0
  fi

  nohup "${SCRIPT_DIR}/watch-runner.sh" "${state_file}" >>"${WATCHER_LOG_FILE}" 2>&1 &
}

spawned=()
for _ in $(seq 1 "${COUNT}"); do
  if state_file="$(spawn_one)"; then
    [[ -n "${state_file}" ]] && spawned+=("${state_file}")
  fi
done

if (( WAIT_FOR_COMPLETION == 1 )); then
  for state_file in "${spawned[@]}"; do
    "${SCRIPT_DIR}/watch-runner.sh" "${state_file}"
  done
else
  for state_file in "${spawned[@]}"; do
    start_detached_watcher "${state_file}"
  done
fi
