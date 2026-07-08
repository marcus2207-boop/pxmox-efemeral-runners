#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

usage() {
  cat <<'USAGE'
Usage: validate-profile.sh [--config PATH]

Validates that a profile file contains the minimum required settings for one
repository-specific runner profile.
USAGE
}

while [[ "$#" -gt 0 ]]; do
  case "$1" in
    --config)
      CONFIG_FILE="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      printf 'unknown argument: %s\n' "$1" >&2
      exit 1
      ;;
  esac
done

if [[ ! -f "${CONFIG_FILE}" ]]; then
  printf 'missing profile file: %s\n' "${CONFIG_FILE}" >&2
  exit 1
fi

# shellcheck source=/dev/null
source "${CONFIG_FILE}"

require_github_repo_config
require_config_value GITHUB_RUNNER_GROUP_ID
require_config_value GITHUB_LABELS
require_config_value RUNNER_NAME_PREFIX
require_config_value STATE_DIR
require_config_value LOG_DIR
require_config_value LOCK_FILE
require_config_value PROXMOX_TEMPLATE_ID
require_config_value PROXMOX_STORAGE
require_config_value PROXMOX_BRIDGE

printf 'Profile OK: %s/%s\n' "${GITHUB_OWNER}" "${GITHUB_REPO}"
printf 'Runner prefix: %s\n' "${RUNNER_NAME_PREFIX}"
printf 'Labels: %s\n' "${GITHUB_LABELS}"
