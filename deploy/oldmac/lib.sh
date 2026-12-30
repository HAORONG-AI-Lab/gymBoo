#!/usr/bin/env bash
# Shared helpers for the oldmac MCP watchdog, alerter, and installer.
# shellcheck shell=bash

gymboo_now() {
  date +%s
}

gymboo_log() {
  printf '%s %s\n' "$(date -u +'%Y-%m-%dT%H:%M:%SZ')" "$*"
}

gymboo_load_env() {
  local env_file=${GYMBOO_WATCHDOG_ENV:-/etc/gymboo/watchdog.env}
  if [[ -f $env_file ]]; then
    set -a
    # shellcheck disable=SC1090
    source "$env_file"
    set +a
  fi

  GYMBOO_COMPOSE_DIR=${GYMBOO_COMPOSE_DIR:-}
  GYMBOO_COMPOSE_FILE=${GYMBOO_COMPOSE_FILE:-docker-compose.prod.yml}
  GYMBOO_COMPOSE_OVERRIDE=${GYMBOO_COMPOSE_OVERRIDE:-}
  GYMBOO_LOCAL_BASE_URL=${GYMBOO_LOCAL_BASE_URL:-http://127.0.0.1:3004}
  GYMBOO_PUBLIC_BASE_URL=${GYMBOO_PUBLIC_BASE_URL:-}
  GYMBOO_HEALTH_TIMEOUT_SECONDS=${GYMBOO_HEALTH_TIMEOUT_SECONDS:-5}
  GYMBOO_FAIL_THRESHOLD=${GYMBOO_FAIL_THRESHOLD:-3}
  GYMBOO_STATE_DIR=${GYMBOO_STATE_DIR:-/var/lib/gymboo}
  GYMBOO_ALERT_REPEAT_SECONDS=${GYMBOO_ALERT_REPEAT_SECONDS:-3600}
  GYMBOO_NTFY_URL=${GYMBOO_NTFY_URL:-}
  GYMBOO_NTFY_TOPIC=${GYMBOO_NTFY_TOPIC:-}
  GYMBOO_ALERT_WEBHOOK_URL=${GYMBOO_ALERT_WEBHOOK_URL:-}
  GYMBOO_TAILSCALE_HTTPS_PORT=${GYMBOO_TAILSCALE_HTTPS_PORT:-8443}
  GYMBOO_TAILSCALE_TARGET=${GYMBOO_TAILSCALE_TARGET:-http://127.0.0.1:3004}
  GYMBOO_DB_CONTAINER=${GYMBOO_DB_CONTAINER:-sparkyfitness-db}
  GYMBOO_SERVER_CONTAINER=${GYMBOO_SERVER_CONTAINER:-sparkyfitness-server}
  GYMBOO_FRONTEND_CONTAINER=${GYMBOO_FRONTEND_CONTAINER:-sparkyfitness-frontend}
}

gymboo_state_file() {
  printf '%s/watchdog.state\n' "$GYMBOO_STATE_DIR"
}

gymboo_read_state() {
  local key=$1
  local default=${2:-}
  local file
  file=$(gymboo_state_file)
  if [[ -f $file ]]; then
    local value
    value=$(awk -F= -v k="$key" '$1 == k { print substr($0, length(k) + 2); exit }' "$file")
    if [[ -n $value ]]; then
      printf '%s\n' "$value"
      return
    fi
  fi
  printf '%s\n' "$default"
}

gymboo_write_state() {
  mkdir -p "$GYMBOO_STATE_DIR"
  local file tmp
  file=$(gymboo_state_file)
  tmp=$(mktemp "${file}.XXXXXX")
  cat >"$tmp"
  mv "$tmp" "$file"
}

gymboo_http_code() {
  local url=$1
  local timeout=${2:-$GYMBOO_HEALTH_TIMEOUT_SECONDS}
  curl --silent --show-error --output /dev/null --max-time "$timeout" \
    --write-out '%{http_code}' "$url" 2>/dev/null || printf '000'
}

gymboo_http_ok() {
  local url=$1
  local timeout=${2:-$GYMBOO_HEALTH_TIMEOUT_SECONDS}
  curl --silent --show-error --fail --output /dev/null --max-time "$timeout" "$url"
}

# MCP is alive when the dedicated liveness route answers, or when GET /mcp
# itself answers (401/405 on images that predate /mcp/health). A timeout or
# connection error is a failure: that is the hung-process case.
gymboo_mcp_alive() {
  local base=${1:-$GYMBOO_LOCAL_BASE_URL}
  local code
  code=$(gymboo_http_code "${base%/}/mcp/health")
  if [[ $code == 200 ]]; then
    return 0
  fi
  code=$(gymboo_http_code "${base%/}/mcp")
  [[ $code == 200 || $code == 401 || $code == 405 ]]
}

gymboo_api_alive() {
  local base=${1:-$GYMBOO_LOCAL_BASE_URL}
  gymboo_http_ok "${base%/}/api/health"
}

gymboo_api_ready() {
  local base=${1:-$GYMBOO_LOCAL_BASE_URL}
  gymboo_http_ok "${base%/}/api/health/ready"
}

gymboo_public_mcp_alive() {
  if [[ -z ${GYMBOO_PUBLIC_BASE_URL} ]]; then
    return 0
  fi
  gymboo_mcp_alive "$GYMBOO_PUBLIC_BASE_URL"
}

gymboo_service_id() {
  local service=$1
  local fallback=$2
  local id=""
  if [[ -n ${GYMBOO_COMPOSE_DIR} ]]; then
    id=$(gymboo_compose ps -q "$service" 2>/dev/null || true)
  fi
  if [[ -z $id ]]; then
    id=$fallback
  fi
  printf '%s\n' "$id"
}

gymboo_container_running() {
  local name=$1
  local status
  status=$(docker inspect --format '{{.State.Status}}' "$name" 2>/dev/null || true)
  [[ $status == running ]]
}

gymboo_container_health() {
  local name=$1
  docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$name" 2>/dev/null || printf 'missing'
}

gymboo_restart_service() {
  local service=$1
  local fallback=$2
  local id
  id=$(gymboo_service_id "$service" "$fallback")
  if docker restart "$id" >/dev/null 2>&1; then
    return 0
  fi
  gymboo_compose up -d "$service"
}

gymboo_compose() {
  local compose_dir=${GYMBOO_COMPOSE_DIR:?GYMBOO_COMPOSE_DIR is required}
  local args=(-f "$GYMBOO_COMPOSE_FILE")
  if [[ -n ${GYMBOO_COMPOSE_OVERRIDE} ]]; then
    args+=(-f "$GYMBOO_COMPOSE_OVERRIDE")
  fi
  (cd "$compose_dir" && docker compose "${args[@]}" "$@")
}

gymboo_tailscale_serve_configured() {
  local status
  if ! command -v tailscale >/dev/null 2>&1; then
    return 1
  fi
  status=$(tailscale serve status 2>/dev/null || true)
  [[ $status == *":${GYMBOO_TAILSCALE_HTTPS_PORT}"* || $status == *"https://${GYMBOO_TAILSCALE_HTTPS_PORT}"* || $status == *"${GYMBOO_TAILSCALE_TARGET}"* ]]
}

gymboo_ensure_tailscale_serve() {
  if ! command -v tailscale >/dev/null 2>&1; then
    gymboo_log "tailscale is not installed; skipping serve persistence"
    return 0
  fi
  if gymboo_tailscale_serve_configured; then
    return 0
  fi
  gymboo_log "tailscale serve is missing; re-applying https=${GYMBOO_TAILSCALE_HTTPS_PORT} -> ${GYMBOO_TAILSCALE_TARGET}"
  tailscale serve --bg --https="${GYMBOO_TAILSCALE_HTTPS_PORT}" "${GYMBOO_TAILSCALE_TARGET}"
}
