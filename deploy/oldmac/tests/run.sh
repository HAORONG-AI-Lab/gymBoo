#!/usr/bin/env bash
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=helpers.sh
source "${ROOT}/tests/helpers.sh"

WORKDIR=$(mktemp -d)
trap 'rm -rf "$WORKDIR"' EXIT

export PATH="${WORKDIR}/bin:${PATH}"
export STUB_ALERT_LOG="${WORKDIR}/alerts.log"
export STUB_DOCKER_LOG="${WORKDIR}/docker.log"
export STUB_TAILSCALE_LOG="${WORKDIR}/tailscale.log"
: >"$STUB_ALERT_LOG"
: >"$STUB_DOCKER_LOG"
: >"$STUB_TAILSCALE_LOG"
make_stub_dir "${WORKDIR}/bin"

export GYMBOO_WATCHDOG_ENV="${WORKDIR}/watchdog.env"
export GYMBOO_STATE_DIR="${WORKDIR}/state"
export GYMBOO_COMPOSE_DIR="${WORKDIR}/compose"
export GYMBOO_FAIL_THRESHOLD=3
export GYMBOO_ALERT_REPEAT_SECONDS=3600
export GYMBOO_NTFY_TOPIC=gymboo-test-topic
export GYMBOO_PUBLIC_BASE_URL=
export GYMBOO_RECOVER_WAIT_SECONDS=0
mkdir -p "$GYMBOO_STATE_DIR" "$GYMBOO_COMPOSE_DIR"
cat >"$GYMBOO_WATCHDOG_ENV" <<EOF
GYMBOO_COMPOSE_DIR=${GYMBOO_COMPOSE_DIR}
GYMBOO_STATE_DIR=${GYMBOO_STATE_DIR}
GYMBOO_FAIL_THRESHOLD=3
GYMBOO_ALERT_REPEAT_SECONDS=3600
GYMBOO_NTFY_TOPIC=gymboo-test-topic
GYMBOO_PUBLIC_BASE_URL=
GYMBOO_RECOVER_WAIT_SECONDS=0
EOF

# --- MCP liveness: dedicated route ---
# shellcheck source=../lib.sh
source "${ROOT}/lib.sh"
gymboo_load_env
STUB_MCP_HEALTH_CODE=200 gymboo_mcp_alive "http://127.0.0.1:3004" \
  || fail "mcp/health 200 should count as alive"

# --- MCP liveness: fallback to GET /mcp 401 ---
STUB_MCP_HEALTH_CODE=404 STUB_MCP_CODE=401 gymboo_mcp_alive "http://127.0.0.1:3004" \
  || fail "GET /mcp 401 should count as alive on older images"

# --- MCP liveness: timeout/connection failure ---
if STUB_CURL_FAIL=1 gymboo_mcp_alive "http://127.0.0.1:3004"; then
  fail "curl failure should count as MCP down"
fi

# --- alert rate limit ---
# shellcheck source=../alert.sh
source "${ROOT}/alert.sh"
gymboo_alert_transition down "first down"
assert_eq "$(wc -l <"$STUB_ALERT_LOG")" "1" "first down alert"
gymboo_alert_transition down "still down"
assert_eq "$(wc -l <"$STUB_ALERT_LOG")" "1" "repeat down within window is suppressed"
gymboo_alert_transition up "recovered"
assert_eq "$(wc -l <"$STUB_ALERT_LOG")" "2" "recovery always alerts"

# Force the repeat window to expire and confirm a reminder is sent.
python3 - <<PY
from pathlib import Path
p = Path("${GYMBOO_STATE_DIR}/watchdog.state")
text = p.read_text()
lines = []
for line in text.splitlines():
    if line.startswith("last_alert_epoch="):
        lines.append("last_alert_epoch=1")
    elif line.startswith("status="):
        lines.append("status=down")
    else:
        lines.append(line)
p.write_text("\n".join(lines) + "\n")
PY
gymboo_alert_transition down "reminder"
assert_eq "$(wc -l <"$STUB_ALERT_LOG")" "3" "down reminder after repeat window"

# --- watchdog: healthy tick does not restart ---
: >"$STUB_DOCKER_LOG"
unset STUB_CURL_FAIL || true
export STUB_MCP_HEALTH_CODE=200 STUB_API_CODE=200 STUB_READY_CODE=200
# shellcheck source=../watchdog.sh
source "${ROOT}/watchdog.sh"
gymboo_watchdog_tick >/dev/null
if grep -q restart "$STUB_DOCKER_LOG"; then
  fail "healthy watchdog tick restarted a container"
fi
assert_eq "$(gymboo_read_state status)" "up" "healthy status"

# --- watchdog: N failures restart the stack ---
export STUB_CURL_FAIL=1
gymboo_watchdog_tick >/dev/null || true
gymboo_watchdog_tick >/dev/null || true
assert_eq "$(gymboo_read_state fail_count)" "2" "fail count before threshold"
if grep -q restart "$STUB_DOCKER_LOG"; then
  fail "watchdog restarted before the failure threshold"
fi
gymboo_watchdog_tick >/dev/null || true
grep -q restart "$STUB_DOCKER_LOG" || fail "watchdog did not restart after N failures"

# Public URL failure must not restart a locally healthy stack.
: >"$STUB_DOCKER_LOG"
unset STUB_CURL_FAIL || true
export STUB_MCP_HEALTH_CODE=200 STUB_API_CODE=200 STUB_READY_CODE=200
export GYMBOO_PUBLIC_BASE_URL=https://oldmac.tail7f3dc4.ts.net:8443
export STUB_PUBLIC_FAIL=1
gymboo_write_state <<EOF
status=up
fail_count=0
last_alert_epoch=0
last_detail=reset
EOF
gymboo_watchdog_tick >/dev/null || true
gymboo_watchdog_tick >/dev/null || true
gymboo_watchdog_tick >/dev/null || true
if grep -q restart "$STUB_DOCKER_LOG"; then
  fail "public probe failure restarted local containers"
fi
export GYMBOO_PUBLIC_BASE_URL=
unset STUB_PUBLIC_FAIL || true

# --- collect script writes one evidence file ---
EVIDENCE="${WORKDIR}/evidence.txt"
bash "${ROOT}/collect-outage-evidence.sh" "2026-12-28 22:25:00" "2026-12-29 17:00:00" "$EVIDENCE" >/dev/null
assert_file_contains "$EVIDENCE" "gymBoo MCP outage evidence"
assert_file_contains "$EVIDENCE" "journal: docker"
assert_file_contains "$EVIDENCE" "tailscale"
assert_file_contains "$EVIDENCE" "logind lid and idle settings"
assert_file_contains "$EVIDENCE" "last reboot and shutdown"

# --- install dry-run ---
GYMBOO_INSTALL_DRY_RUN=1 bash "${ROOT}/install.sh" >"${WORKDIR}/install.out"
assert_file_contains "${WORKDIR}/install.out" "DRY_RUN"
GYMBOO_INSTALL_DRY_RUN=1 bash "${ROOT}/rollback.sh" >"${WORKDIR}/rollback.out"
assert_file_contains "${WORKDIR}/rollback.out" "DRY_RUN"

printf 'All oldmac deploy tests passed\n'
