#!/usr/bin/env bash
# Install oldmac MCP resilience: Compose unit, watchdog, Tailscale Serve,
# laptop lid/sleep hardening, and alerting config. Does not start the stack
# unless GYMBOO_INSTALL_START=1.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "${SCRIPT_DIR}/../.." && pwd)
LIBDIR=${GYMBOO_LIBDIR:-/usr/local/lib/gymboo}
ENV_DIR=${GYMBOO_ENV_DIR:-/etc/gymboo}
STATE_DIR=${GYMBOO_STATE_DIR:-/var/lib/gymboo}
SYSTEMD_DIR=${GYMBOO_SYSTEMD_DIR:-/etc/systemd/system}
LOGIND_DIR=${GYMBOO_LOGIND_DIR:-/etc/systemd/logind.conf.d}
DRY_RUN=${GYMBOO_INSTALL_DRY_RUN:-0}

if [[ ${EUID} -ne 0 && $DRY_RUN != 1 ]]; then
  printf 'install.sh must run as root (or set GYMBOO_INSTALL_DRY_RUN=1)\n' >&2
  exit 1
fi

COMPOSE_DIR=${GYMBOO_COMPOSE_DIR:-${REPO_ROOT}/docker}
COMPOSE_FILE=${GYMBOO_COMPOSE_FILE:-docker-compose.prod.yml}
COMPOSE_OVERRIDE=${GYMBOO_COMPOSE_OVERRIDE:-${SCRIPT_DIR}/docker-compose.oldmac.yml}

run() {
  if [[ $DRY_RUN == 1 ]]; then
    printf 'DRY_RUN: %s\n' "$*"
    return 0
  fi
  "$@"
}

install_file() {
  local src=$1 dest=$2 mode=$3
  run mkdir -p "$(dirname "$dest")"
  run install -m "$mode" "$src" "$dest"
}

render_unit() {
  local src=$1 dest=$2
  run mkdir -p "$(dirname "$dest")"
  if [[ $DRY_RUN == 1 ]]; then
    printf 'DRY_RUN: render %s -> %s\n' "$src" "$dest"
    return 0
  fi
  sed \
    -e "s|@COMPOSE_DIR@|${COMPOSE_DIR}|g" \
    -e "s|@COMPOSE_FILE@|${COMPOSE_FILE}|g" \
    -e "s|@COMPOSE_OVERRIDE@|${COMPOSE_OVERRIDE}|g" \
    -e "s|@LIBDIR@|${LIBDIR}|g" \
    "$src" >"$dest"
  chmod 644 "$dest"
}

run mkdir -p "$LIBDIR" "$ENV_DIR" "$STATE_DIR" "$SYSTEMD_DIR" "$LOGIND_DIR"

install_file "${SCRIPT_DIR}/lib.sh" "${LIBDIR}/lib.sh" 755
install_file "${SCRIPT_DIR}/alert.sh" "${LIBDIR}/alert.sh" 755
install_file "${SCRIPT_DIR}/watchdog.sh" "${LIBDIR}/watchdog.sh" 755
install_file "${SCRIPT_DIR}/collect-outage-evidence.sh" "${LIBDIR}/collect-outage-evidence.sh" 755
install_file "${SCRIPT_DIR}/apply-tailscale-serve.sh" "${LIBDIR}/apply-tailscale-serve.sh" 755
install_file "${SCRIPT_DIR}/rollback.sh" "${LIBDIR}/rollback.sh" 755

if [[ ! -f ${ENV_DIR}/watchdog.env ]]; then
  if [[ $DRY_RUN == 1 ]]; then
    printf 'DRY_RUN: write %s/watchdog.env\n' "$ENV_DIR"
  else
    cat >"${ENV_DIR}/watchdog.env" <<EOF
GYMBOO_COMPOSE_DIR=${COMPOSE_DIR}
GYMBOO_COMPOSE_FILE=${COMPOSE_FILE}
GYMBOO_COMPOSE_OVERRIDE=${COMPOSE_OVERRIDE}
GYMBOO_LOCAL_BASE_URL=http://127.0.0.1:3004
GYMBOO_PUBLIC_BASE_URL=https://oldmac.tail7f3dc4.ts.net:8443
GYMBOO_HEALTH_TIMEOUT_SECONDS=5
GYMBOO_FAIL_THRESHOLD=3
GYMBOO_RECOVER_WAIT_SECONDS=8
GYMBOO_STATE_DIR=${STATE_DIR}
GYMBOO_ALERT_REPEAT_SECONDS=3600
GYMBOO_TAILSCALE_HTTPS_PORT=8443
GYMBOO_TAILSCALE_TARGET=http://127.0.0.1:3004
# Set one or both of these on the host. Do not commit them.
# GYMBOO_NTFY_TOPIC=
# GYMBOO_NTFY_URL=
# GYMBOO_ALERT_WEBHOOK_URL=
EOF
    chmod 600 "${ENV_DIR}/watchdog.env"
  fi
fi

install_file "${SCRIPT_DIR}/logind/99-gymboo-laptop-server.conf" \
  "${LOGIND_DIR}/99-gymboo-laptop-server.conf" 644

render_unit "${SCRIPT_DIR}/systemd/gymboo-compose.service" \
  "${SYSTEMD_DIR}/gymboo-compose.service"
render_unit "${SCRIPT_DIR}/systemd/gymboo-mcp-watchdog.service" \
  "${SYSTEMD_DIR}/gymboo-mcp-watchdog.service"
install_file "${SCRIPT_DIR}/systemd/gymboo-mcp-watchdog.timer" \
  "${SYSTEMD_DIR}/gymboo-mcp-watchdog.timer" 644
install_file "${SCRIPT_DIR}/systemd/gymboo-tailscale-serve.service" \
  "${SYSTEMD_DIR}/gymboo-tailscale-serve.service" 644
install_file "${SCRIPT_DIR}/systemd/gymboo-laptop-server.service" \
  "${SYSTEMD_DIR}/gymboo-laptop-server.service" 644

run systemctl daemon-reload
run systemctl restart systemd-logind
run systemctl mask sleep.target suspend.target hibernate.target hybrid-sleep.target
run systemctl enable gymboo-laptop-server.service
run systemctl enable gymboo-compose.service
run systemctl enable gymboo-tailscale-serve.service
run systemctl enable --now gymboo-mcp-watchdog.timer

if [[ ${GYMBOO_INSTALL_START:-0} == 1 ]]; then
  run systemctl start gymboo-laptop-server.service
  run systemctl start gymboo-compose.service
  run systemctl start gymboo-tailscale-serve.service
fi

printf 'Installed gymBoo oldmac resilience files.\n'
printf 'Edit %s/watchdog.env to set ntfy or webhook destinations, then:\n' "$ENV_DIR"
printf '  sudo systemctl start gymboo-compose.service gymboo-tailscale-serve.service\n'
printf 'Rollback: sudo %s/rollback.sh\n' "$LIBDIR"
