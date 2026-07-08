#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

TEMPLATE_OSTEMPLATE="${TEMPLATE_OSTEMPLATE:-local:vztmpl/debian-12-standard_12.7-1_amd64.tar.zst}"
TEMPLATE_HOSTNAME="${TEMPLATE_HOSTNAME:-gha-runner-template}"
TEMPLATE_PASSWORD="${TEMPLATE_PASSWORD:-$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n')}"

usage() {
  cat <<'USAGE'
Usage: build-template.sh [--template-id VMID] [--ostemplate STORAGE:PATH]

Creates an unprivileged Proxmox LXC template with Docker-in-LXC and the
official GitHub Actions runner installed, but without tokens or workspaces.
USAGE
}

while [[ "$#" -gt 0 ]]; do
  case "$1" in
    --template-id)
      PROXMOX_TEMPLATE_ID="$2"
      shift 2
      ;;
    --ostemplate)
      TEMPLATE_OSTEMPLATE="$2"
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
ensure_state_dirs

if pct_exists "${PROXMOX_TEMPLATE_ID}"; then
  die "template VMID already exists: ${PROXMOX_TEMPLATE_ID}"
fi

features="nesting=1"
if [[ "${PROXMOX_KEYCTL}" == "1" ]]; then
  features="${features},keyctl=1"
fi

log "Creating unprivileged LXC template ${PROXMOX_TEMPLATE_ID} from ${TEMPLATE_OSTEMPLATE}"
pct create "${PROXMOX_TEMPLATE_ID}" "${TEMPLATE_OSTEMPLATE}" \
  --hostname "${TEMPLATE_HOSTNAME}" \
  --unprivileged 1 \
  --cores "${RUNNER_CORES}" \
  --memory "${RUNNER_MEMORY_MB}" \
  --rootfs "${PROXMOX_STORAGE}:${RUNNER_DISK_GB}" \
  --net0 "name=eth0,bridge=${PROXMOX_BRIDGE},ip=dhcp" \
  --features "${features}" \
  --password "${TEMPLATE_PASSWORD}"

[[ -z "${PROXMOX_NAMESERVER}" ]] || pct set "${PROXMOX_TEMPLATE_ID}" --nameserver "${PROXMOX_NAMESERVER}"
[[ -z "${PROXMOX_SEARCHDOMAIN}" ]] || pct set "${PROXMOX_TEMPLATE_ID}" --searchdomain "${PROXMOX_SEARCHDOMAIN}"

pct start "${PROXMOX_TEMPLATE_ID}"
sleep 5
pct push "${PROXMOX_TEMPLATE_ID}" "${SCRIPT_DIR}/install-runner-template.sh" /root/install-runner-template.sh --perms 0755
pct exec "${PROXMOX_TEMPLATE_ID}" -- env \
  "ACTIONS_RUNNER_VERSION=${ACTIONS_RUNNER_VERSION}" \
  "PYTHON_TOOLCACHE_VERSION=${PYTHON_TOOLCACHE_VERSION}" \
  "NODE_TOOLCACHE_VERSION=${NODE_TOOLCACHE_VERSION}" \
  "RUNNER_ARCH=${RUNNER_ARCH}" \
  bash /root/install-runner-template.sh
pct exec "${PROXMOX_TEMPLATE_ID}" -- docker run --rm hello-world
pct exec "${PROXMOX_TEMPLATE_ID}" -- bash -lc "/opt/hostedtoolcache/Python/${PYTHON_TOOLCACHE_VERSION}/x64/bin/python3 --version"

log "Pre-pulling key Docker images to template cache"
pct exec "${PROXMOX_TEMPLATE_ID}" -- docker pull public.ecr.aws/docker/library/python:3.14.6-slim
pct exec "${PROXMOX_TEMPLATE_ID}" -- docker pull public.ecr.aws/docker/library/postgres:15-alpine
pct exec "${PROXMOX_TEMPLATE_ID}" -- docker pull public.ecr.aws/docker/library/redis:7-alpine
pct exec "${PROXMOX_TEMPLATE_ID}" -- docker pull ghcr.io/aquasecurity/trivy:0.58.1
pct exec "${PROXMOX_TEMPLATE_ID}" -- docker pull ghcr.io/gitleaks/gitleaks:v8.24.2

log "Pruning unused Docker build cache and containers"
pct exec "${PROXMOX_TEMPLATE_ID}" -- docker container prune -f
pct exec "${PROXMOX_TEMPLATE_ID}" -- docker builder prune -af

pct exec "${PROXMOX_TEMPLATE_ID}" -- bash -lc 'systemctl stop docker.socket docker containerd || true; rm -rf /opt/actions-runner/_work/* /opt/actions-runner/_diag/* /home/runner/.cache/* /root/.cache/*'
pct shutdown "${PROXMOX_TEMPLATE_ID}" --timeout 60 || pct stop "${PROXMOX_TEMPLATE_ID}"
pct template "${PROXMOX_TEMPLATE_ID}"
log "Template ${PROXMOX_TEMPLATE_ID} is ready"
