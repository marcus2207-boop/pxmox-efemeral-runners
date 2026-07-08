#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
INSTALL_ROOT="$(cd -- "${SCRIPT_DIR}/../.." && pwd)"
SYSTEMD_DIR="${SYSTEMD_DIR:-/etc/systemd/system}"
CONFIG_DIR="${CONFIG_DIR:-/etc/pxmox-ephemeral-runners}"
SECRETS_DIR="${SECRETS_DIR:-/root/.config/pxmox-ephemeral-runners}"

usage() {
  cat <<'USAGE'
Usage: install-host.sh [--install-root PATH]

Installs the generic systemd units and host-side directories for the Proxmox
ephemeral runner platform.
USAGE
}

while [[ "$#" -gt 0 ]]; do
  case "$1" in
    --install-root)
      INSTALL_ROOT="$2"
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

install -d -m 0700 "${CONFIG_DIR}" "${SECRETS_DIR}" "${SECRETS_DIR}/docker"
install -d -m 0755 "${SYSTEMD_DIR}"

install -m 0644 "${SCRIPT_DIR}/systemd/pxmox-ephemeral-runners@.service" \
  "${SYSTEMD_DIR}/pxmox-ephemeral-runners@.service"
install -m 0644 "${SCRIPT_DIR}/systemd/pxmox-ephemeral-runners@.timer" \
  "${SYSTEMD_DIR}/pxmox-ephemeral-runners@.timer"

if [[ ! -f "${SECRETS_DIR}/github-token" ]]; then
  install -m 0600 /dev/null "${SECRETS_DIR}/github-token"
fi

printf 'Installed systemd units to %s\n' "${SYSTEMD_DIR}"
printf 'Created profile directory %s\n' "${CONFIG_DIR}"
printf 'Created secrets directory %s\n' "${SECRETS_DIR}"
printf 'Expected repository checkout path: %s\n' "${INSTALL_ROOT}"
printf 'Run: systemctl daemon-reload\n'
