#!/usr/bin/env bash
# Send a down or recovery alert through ntfy and/or a generic webhook.
# Destinations come from the environment; nothing secret lives in the repo.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
source "${SCRIPT_DIR}/lib.sh"

gymboo_alert_destination_configured() {
  [[ -n ${GYMBOO_NTFY_URL} || -n ${GYMBOO_NTFY_TOPIC} || -n ${GYMBOO_ALERT_WEBHOOK_URL} ]]
}

gymboo_ntfy_endpoint() {
  if [[ -n ${GYMBOO_NTFY_URL} ]]; then
    printf '%s\n' "$GYMBOO_NTFY_URL"
    return
  fi
  if [[ -n ${GYMBOO_NTFY_TOPIC} ]]; then
    printf 'https://ntfy.sh/%s\n' "$GYMBOO_NTFY_TOPIC"
  fi
}

gymboo_send_alert() {
  local title=$1
  local body=$2
  local priority=${3:-default}
  local sent=0
  local ntfy_url

  ntfy_url=$(gymboo_ntfy_endpoint || true)
  if [[ -n $ntfy_url ]]; then
    if curl --silent --show-error --fail --max-time 10 \
      -H "Title: ${title}" \
      -H "Priority: ${priority}" \
      -H "Tags: gymboo,mcp" \
      -d "$body" \
      "$ntfy_url" >/dev/null; then
      sent=1
    else
      gymboo_log "ntfy alert failed"
    fi
  fi

  if [[ -n ${GYMBOO_ALERT_WEBHOOK_URL} ]]; then
    local payload
    payload=$(TITLE="$title" BODY="$body" PRIORITY="$priority" python3 - <<'PY'
import json, os
print(json.dumps({
    "title": os.environ["TITLE"],
    "body": os.environ["BODY"],
    "priority": os.environ["PRIORITY"],
}))
PY
)
    if curl --silent --show-error --fail --max-time 10 \
      -H 'Content-Type: application/json' \
      -d "$payload" \
      "$GYMBOO_ALERT_WEBHOOK_URL" >/dev/null; then
      sent=1
    else
      gymboo_log "webhook alert failed"
    fi
  fi

  if [[ $sent -eq 0 ]]; then
    gymboo_log "no alert destination configured or every destination failed: ${title}"
    return 1
  fi
}

# Rate-limit repeats of the same state. A state change (up <-> down) always
# sends. While down, a reminder is sent at most once per repeat window.
gymboo_alert_transition() {
  local new_status=$1
  local detail=$2
  local previous last_alert now
  previous=$(gymboo_read_state status unknown)
  last_alert=$(gymboo_read_state last_alert_epoch 0)
  now=$(gymboo_now)

  if [[ $new_status == "$previous" ]]; then
    if [[ $new_status == down ]]; then
      if (( now - last_alert < GYMBOO_ALERT_REPEAT_SECONDS )); then
        return 0
      fi
    else
      return 0
    fi
  fi

  if ! gymboo_alert_destination_configured; then
    gymboo_log "alert skipped (${new_status}): no ntfy topic/URL or webhook configured"
    return 0
  fi

  if [[ $new_status == down ]]; then
    gymboo_send_alert "gymBoo MCP down" "$detail" high || true
  else
    gymboo_send_alert "gymBoo MCP recovered" "$detail" default || true
  fi

  gymboo_write_state <<EOF
status=${new_status}
fail_count=$(gymboo_read_state fail_count 0)
last_alert_epoch=${now}
last_detail=${detail}
EOF
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  gymboo_load_env
  gymboo_alert_transition "${1:?status up|down required}" "${2:-}"
fi
