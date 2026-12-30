#!/usr/bin/env bash
# shellcheck shell=bash

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

assert_eq() {
  local got=$1 expected=$2 msg=$3
  if [[ $got != "$expected" ]]; then
    fail "${msg}: expected '${expected}', got '${got}'"
  fi
}

assert_file_contains() {
  local file=$1 needle=$2
  grep -F -q -- "$needle" "$file" || fail "${file} does not contain ${needle}"
}

make_stub_dir() {
  local dir=$1
  mkdir -p "$dir"
  cat >"${dir}/curl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
url=""
write_out=""
fail_flag=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --write-out) write_out=$2; shift 2 ;;
    --output|-o) shift 2 ;;
    --max-time|--silent|--show-error|--fail|-sS|-fsS|-s|-S|-f|-D) 
      if [[ $1 == --fail || $1 == -f || $1 == -fsS ]]; then fail_flag=1; fi
      if [[ $1 == --max-time ]]; then shift; fi
      shift
      ;;
    -H|-d|-w) shift 2 ;;
    --*) shift ;;
    http*) url=$1; shift ;;
    *) shift ;;
  esac
done
code=000
body=""
case "$url" in
  */mcp/health) code=${STUB_MCP_HEALTH_CODE:-200}; body='{"status":"UP","mcp":true}' ;;
  */mcp) code=${STUB_MCP_CODE:-401} ;;
  */api/health/ready) code=${STUB_READY_CODE:-200}; body='{"status":"READY"}' ;;
  */api/health) code=${STUB_API_CODE:-200}; body='{"status":"UP"}' ;;
  https://ntfy.sh/*|https://example.invalid/*) code=200; printf '%s\n' "$url" >>"${STUB_ALERT_LOG}" ;;
  *) code=${STUB_DEFAULT_CODE:-200} ;;
esac
if [[ -n ${STUB_CURL_FAIL:-} ]]; then
  code=000
fi
if [[ -n ${GYMBOO_PUBLIC_BASE_URL:-} && $url == "${GYMBOO_PUBLIC_BASE_URL%/}"* && ${STUB_PUBLIC_FAIL:-0} == 1 ]]; then
  code=000
fi
if [[ -n $write_out ]]; then
  printf '%s' "$code"
  exit 0
fi
if [[ $fail_flag -eq 1 && $code != 200 ]]; then
  exit 22
fi
printf '%s' "$body"
EOF
  chmod +x "${dir}/curl"

  cat >"${dir}/docker" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"${STUB_DOCKER_LOG}"
if [[ ${1:-} == inspect ]]; then
  printf 'running\n'
  exit 0
fi
if [[ ${1:-} == restart ]]; then
  exit 0
fi
if [[ ${1:-} == compose ]]; then
  if [[ " $* " == *" ps "* ]]; then
    printf 'stub-container\n'
  fi
  exit 0
fi
exit 0
EOF
  chmod +x "${dir}/docker"

  cat >"${dir}/tailscale" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"${STUB_TAILSCALE_LOG}"
if [[ ${1:-} == serve && ${2:-} == status ]]; then
  if [[ ${STUB_SERVE_MISSING:-0} == 1 ]]; then
    printf 'No serve config\n'
  else
    printf 'https://oldmac.tail7f3dc4.ts.net:8443 -> http://127.0.0.1:3004\n'
  fi
  exit 0
fi
exit 0
EOF
  chmod +x "${dir}/tailscale"

  cat >"${dir}/flock" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
  chmod +x "${dir}/flock"
}
