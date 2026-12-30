#!/usr/bin/env bash
# Remove oldmac MCP watchdog, Tailscale Serve unit, and laptop hardening.
# Leaves the Compose stack, database volume, and /etc/gymboo/watchdog.env.
set -euo pipefail

LIBDIR=${GYMBOO_LIBDIR:-/usr/local/lib/gymboo}
SYSTEMD_DIR=${GYMBOO_SYSTEMD_DIR:-/etc/systemd/system}
LOGIND_DIR=${GYMBOO_LOGIND_DIR:-/etc/systemd/logind.conf.d}
DRY_RUN=${GYMBOO_INSTALL_DRY_RUN:-0}

if [[ ${EUID} -ne 0 && $DRY_RUN != 1 ]]; then
  printf 'rollback.sh must run as root (or set GYMBOO_INSTALL_DRY_RUN=1)\n' >&2
  exit 1
fi

run() {
  if [[ $DRY_RUN == 1 ]]; then
    printf 'DRY_RUN: %s\n' "$*"
    return 0
  fi
  "$@"
}

run systemctl disable --now gymboo-mcp-watchdog.timer || true
run systemctl disable --now gymboo-mcp-watchdog.service || true
run systemctl disable --now gymboo-tailscale-serve.service || true
run systemctl disable --now gymboo-compose.service || true
run systemctl disable --now gymboo-laptop-server.service || true
run systemctl unmask sleep.target suspend.target hibernate.target hybrid-sleep.target || true

run rm -f \
  "${SYSTEMD_DIR}/gymboo-mcp-watchdog.timer" \
  "${SYSTEMD_DIR}/gymboo-mcp-watchdog.service" \
  "${SYSTEMD_DIR}/gymboo-tailscale-serve.service" \
  "${SYSTEMD_DIR}/gymboo-compose.service" \
  "${SYSTEMD_DIR}/gymboo-laptop-server.service" \
  "${LOGIND_DIR}/99-gymboo-laptop-server.conf"

run systemctl daemon-reload
run systemctl restart systemd-logind || true

run rm -rf "$LIBDIR"

printf 'Rolled back gymBoo oldmac resilience units.\n'
printf 'The Compose stack and /etc/gymboo/watchdog.env were left in place.\n'
printf 'If Tailscale Serve should stay up, re-apply it with:\n'
printf '  sudo tailscale serve --bg --https=8443 http://127.0.0.1:3004\n'
