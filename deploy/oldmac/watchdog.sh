#!/usr/bin/env bash
# Probe local MCP/API health, restore tailscale serve, and restart the Compose
# stack after GYMBOO_FAIL_THRESHOLD consecutive failures.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
source "${SCRIPT_DIR}/lib.sh"
# shellcheck source=alert.sh
source "${SCRIPT_DIR}/alert.sh"

gymboo_probe_report() {
  local mcp_ok=0 api_ok=0 ready_ok=0 public_ok=0 serve_ok=0
  gymboo_mcp_alive "$GYMBOO_LOCAL_BASE_URL" && mcp_ok=1
  gymboo_api_alive "$GYMBOO_LOCAL_BASE_URL" && api_ok=1
  gymboo_api_ready "$GYMBOO_LOCAL_BASE_URL" && ready_ok=1
  gymboo_public_mcp_alive && public_ok=1
  if command -v tailscale >/dev/null 2>&1; then
    gymboo_tailscale_serve_configured && serve_ok=1
  else
    serve_ok=1
  fi
  printf 'mcp=%s api=%s ready=%s public=%s serve=%s db=%s server=%s frontend=%s\n' \
    "$mcp_ok" "$api_ok" "$ready_ok" "$public_ok" "$serve_ok" \
    "$(gymboo_container_health "$(gymboo_service_id sparkyfitness-db "$GYMBOO_DB_CONTAINER")")" \
    "$(gymboo_container_health "$(gymboo_service_id sparkyfitness-server "$GYMBOO_SERVER_CONTAINER")")" \
    "$(gymboo_container_health "$(gymboo_service_id sparkyfitness-frontend "$GYMBOO_FRONTEND_CONTAINER")")"
}

gymboo_local_healthy() {
  gymboo_mcp_alive "$GYMBOO_LOCAL_BASE_URL" && gymboo_api_alive "$GYMBOO_LOCAL_BASE_URL" && gymboo_api_ready "$GYMBOO_LOCAL_BASE_URL"
}

# Public Tailscale reachability is reported and alerted, but a tailnet or WAN
# failure must not restart local containers.
gymboo_stack_healthy() {
  gymboo_local_healthy && gymboo_public_mcp_alive
}

gymboo_recover_stack() {
  gymboo_log "recovering gymBoo stack"
  gymboo_ensure_tailscale_serve || gymboo_log "tailscale serve re-apply failed"

  local db_id server_id frontend_id
  db_id=$(gymboo_service_id sparkyfitness-db "$GYMBOO_DB_CONTAINER")
  server_id=$(gymboo_service_id sparkyfitness-server "$GYMBOO_SERVER_CONTAINER")
  frontend_id=$(gymboo_service_id sparkyfitness-frontend "$GYMBOO_FRONTEND_CONTAINER")

  if ! gymboo_container_running "$db_id" \
    || [[ $(gymboo_container_health "$db_id") == unhealthy ]]; then
    gymboo_log "restarting database container"
    gymboo_restart_service sparkyfitness-db "$GYMBOO_DB_CONTAINER"
  fi

  if ! gymboo_api_ready "$GYMBOO_LOCAL_BASE_URL" || ! gymboo_container_running "$server_id" \
    || [[ $(gymboo_container_health "$server_id") == unhealthy ]]; then
    gymboo_log "restarting server container"
    gymboo_restart_service sparkyfitness-server "$GYMBOO_SERVER_CONTAINER"
  fi

  if ! gymboo_mcp_alive "$GYMBOO_LOCAL_BASE_URL" || ! gymboo_api_alive "$GYMBOO_LOCAL_BASE_URL" \
    || ! gymboo_container_running "$frontend_id" \
    || [[ $(gymboo_container_health "$frontend_id") == unhealthy ]]; then
    gymboo_log "restarting frontend container"
    gymboo_restart_service sparkyfitness-frontend "$GYMBOO_FRONTEND_CONTAINER"
  fi

  if ! gymboo_local_healthy; then
    gymboo_log "stack still unhealthy; bringing Compose up"
    gymboo_compose up -d
  fi
}

gymboo_watchdog_tick() {
  mkdir -p "$GYMBOO_STATE_DIR"
  local lock="${GYMBOO_STATE_DIR}/watchdog.lock"
  exec 9>"$lock"
  if ! flock -n 9; then
    gymboo_log "watchdog already running"
    return 0
  fi

  gymboo_ensure_tailscale_serve || true

  local report fail_count
  report=$(gymboo_probe_report)
  fail_count=$(gymboo_read_state fail_count 0)

  if gymboo_local_healthy && ! gymboo_public_mcp_alive; then
    gymboo_ensure_tailscale_serve || true
  fi

  if gymboo_stack_healthy; then
    if [[ $(gymboo_read_state status unknown) == down ]]; then
      gymboo_log "recovered: ${report}"
      gymboo_write_state <<EOF
status=down
fail_count=0
last_alert_epoch=$(gymboo_read_state last_alert_epoch 0)
last_detail=${report}
EOF
      gymboo_alert_transition up "MCP is answering again. ${report}"
    else
      gymboo_write_state <<EOF
status=up
fail_count=0
last_alert_epoch=$(gymboo_read_state last_alert_epoch 0)
last_detail=${report}
EOF
    fi
    gymboo_log "healthy: ${report}"
    return 0
  fi

  fail_count=$((fail_count + 1))
  gymboo_write_state <<EOF
status=$(gymboo_read_state status unknown)
fail_count=${fail_count}
last_alert_epoch=$(gymboo_read_state last_alert_epoch 0)
last_detail=${report}
EOF
  gymboo_log "unhealthy (${fail_count}/${GYMBOO_FAIL_THRESHOLD}): ${report}"

  if (( fail_count < GYMBOO_FAIL_THRESHOLD )); then
    return 0
  fi

  if gymboo_local_healthy; then
    gymboo_ensure_tailscale_serve || true
  else
    gymboo_recover_stack
  fi
  sleep "${GYMBOO_RECOVER_WAIT_SECONDS:-8}"
  report=$(gymboo_probe_report)

  if gymboo_stack_healthy; then
    gymboo_log "recovery succeeded: ${report}"
    gymboo_write_state <<EOF
status=down
fail_count=0
last_alert_epoch=$(gymboo_read_state last_alert_epoch 0)
last_detail=${report}
EOF
    gymboo_alert_transition up "Watchdog restarted the stack and MCP is answering. ${report}"
    return 0
  fi

  gymboo_write_state <<EOF
status=down
fail_count=${fail_count}
last_alert_epoch=$(gymboo_read_state last_alert_epoch 0)
last_detail=${report}
EOF
  gymboo_alert_transition down "MCP health check failed ${fail_count} times. ${report}"
  gymboo_log "still down after recovery: ${report}"
  return 1
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  gymboo_load_env
  gymboo_watchdog_tick
fi
