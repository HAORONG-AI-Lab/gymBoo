#!/usr/bin/env bash
# Collect host, Docker, Tailscale, and power-management evidence for an outage
# window into one file. Defaults cover the 2026-12-28/29 MCP incident.
set -u

SINCE=${1:-"2026-12-28 22:25:00"}
UNTIL=${2:-"2026-12-29 17:00:00"}
TZ_NAME=${GYMBOO_EVIDENCE_TZ:-America/Toronto}
OUT=${3:-"./gymboo-outage-evidence-$(date +%Y%m%dT%H%M%S).txt"}
COMPOSE_DIR=${GYMBOO_COMPOSE_DIR:-}
COMPOSE_FILE=${GYMBOO_COMPOSE_FILE:-docker-compose.prod.yml}

section() {
  printf '\n===== %s =====\n' "$1"
}

run() {
  printf '+ %s\n' "$*"
  "$@" 2>&1 || printf '(exit %s)\n' "$?"
}

have() {
  command -v "$1" >/dev/null 2>&1
}

compose() {
  docker compose -f "${COMPOSE_DIR}/${COMPOSE_FILE}" "$@"
}

inspect_format='name={{.Name}} status={{.State.Status}} exit={{.State.ExitCode}} oom={{.State.OOMKilled}} restarts={{.RestartCount}} started={{.State.StartedAt}} finished={{.State.FinishedAt}} health={{if .State.Health}}{{.State.Health.Status}}{{end}} error={{.State.Error}}'

{
  printf 'gymBoo MCP outage evidence\n'
  printf 'collected_at=%s\n' "$(date -Is)"
  printf 'window_since=%s\n' "$SINCE"
  printf 'window_until=%s\n' "$UNTIL"
  printf 'assumed_timezone=%s\n' "$TZ_NAME"
  printf 'host=%s\n' "$(hostname -f 2>/dev/null || hostname)"

  section "clock and uptime"
  run date -Is
  run timedatectl
  run uptime
  run cat /proc/uptime

  section "journal: docker"
  if have journalctl; then
    run journalctl -u docker -u docker.service --since "$SINCE" --until "$UNTIL" --no-pager
    run journalctl -u containerd --since "$SINCE" --until "$UNTIL" --no-pager
  fi

  section "journal: tailscaled"
  if have journalctl; then
    run journalctl -u tailscaled --since "$SINCE" --until "$UNTIL" --no-pager
  fi

  section "journal: gymboo units"
  if have journalctl; then
    run journalctl -u gymboo-compose -u gymboo-mcp-watchdog -u gymboo-tailscale-serve -u gymboo-laptop-server --since "$SINCE" --until "$UNTIL" --no-pager
  fi

  section "journal: suspend, resume, lid, OOM"
  if have journalctl; then
    run journalctl --since "$SINCE" --until "$UNTIL" --no-pager -g 'suspend|resume|lid|PM:|Out of memory|oom-kill|tailscaled|docker'
  fi

  section "kernel OOM and power messages"
  if have dmesg; then
    run dmesg -T
  fi
  if [[ -r /var/log/kern.log ]]; then
    run grep -E 'Out of memory|oom-kill|suspend|Lid' /var/log/kern.log
  fi
  if [[ -r /var/log/syslog ]]; then
    run grep -E 'Out of memory|oom-kill|suspend|Lid' /var/log/syslog
  fi

  section "last reboot and shutdown"
  run last -x
  run who -b
  run last reboot

  section "logind lid and idle settings"
  run cat /etc/systemd/logind.conf
  run ls -la /etc/systemd/logind.conf.d
  if [[ -d /etc/systemd/logind.conf.d ]]; then
    run grep -R . /etc/systemd/logind.conf.d
  fi
  run systemctl status sleep.target suspend.target hibernate.target hybrid-sleep.target --no-pager
  run systemctl is-enabled sleep.target suspend.target hibernate.target hybrid-sleep.target
  if [[ -r /proc/acpi/button/lid/LID/state ]]; then
    run cat /proc/acpi/button/lid/LID/state
  elif [[ -r /proc/acpi/button/lid/LID0/state ]]; then
    run cat /proc/acpi/button/lid/LID0/state
  else
    printf 'no ACPI lid state file\n'
  fi

  section "docker containers"
  if have docker; then
    run docker ps -a --no-trunc
    run docker events --since "$SINCE" --until "$UNTIL" --format '{{.Time}} {{.Type}} {{.Action}} {{.Actor.Attributes.name}}'
    for name in sparkyfitness-db sparkyfitness-server sparkyfitness-frontend; do
      section "inspect ${name}"
      run docker inspect --format "$inspect_format" "$name"
    done
    if [[ -n $COMPOSE_DIR && -d $COMPOSE_DIR ]]; then
      section "compose ps"
      run compose ps -a
      for service in sparkyfitness-db sparkyfitness-server sparkyfitness-frontend; do
        id=$(compose ps -q "$service" 2>/dev/null || true)
        if [[ -n $id ]]; then
          section "inspect compose ${service} ${id}"
          run docker inspect --format "$inspect_format" "$id"
          section "logs ${service}"
          run docker logs --since "$SINCE" --until "$UNTIL" "$id"
        fi
      done
    else
      for name in sparkyfitness-db sparkyfitness-server sparkyfitness-frontend; do
        section "logs ${name}"
        run docker logs --since "$SINCE" --until "$UNTIL" "$name"
      done
      printf '\nSet GYMBOO_COMPOSE_DIR to the directory that holds docker-compose.prod.yml so Compose can resolve unnamed server/frontend containers.\n'
    fi
  else
    printf 'docker is not installed or not on PATH\n'
  fi

  section "listening sockets"
  run ss -lntp

  section "current health probes"
  run curl -sS -m 5 -D - http://127.0.0.1:3004/mcp/health
  run curl -sS -m 5 -o /dev/null -w 'GET /mcp -> %{http_code}\n' http://127.0.0.1:3004/mcp
  run curl -sS -m 5 -D - http://127.0.0.1:3004/api/health
  run curl -sS -m 5 -D - http://127.0.0.1:3004/api/health/ready

  section "tailscale"
  if have tailscale; then
    run tailscale status
    run tailscale serve status
    run tailscale funnel status
  else
    printf 'tailscale is not installed or not on PATH\n'
  fi

  section "memory disk load"
  run free -h
  run df -h
  run cat /proc/loadavg
} >"$OUT"

printf 'Wrote %s\n' "$OUT"
