# gymBoo MCP on oldmac

This host is a 2014 13" MacBook Pro running Ubuntu Server 24.04. gymBoo is the SparkyFitness Compose stack. The MCP endpoint is served in-process at `/mcp` and reached through the frontend nginx on `127.0.0.1:3004`, then published on the tailnet with Tailscale Serve:

`https://oldmac.tail7f3dc4.ts.net:8443/mcp`

The stack is Docker Compose (`docker/docker-compose.prod.yml`), not a host Node process. There is no existing `DEPLOY_OLDMAC.md` in the tree; this file is the oldmac runbook.

The 2026-12-28 22:25 to 2026-12-29 17:00 America/Toronto outage left the tailnet reachable while MCP did not answer. Root cause is unknown until `collect-outage-evidence.sh` is run on the box. The files in `deploy/oldmac/` add evidence collection, health checks, auto-recovery, laptop power hardening, persistent Tailscale Serve, and down/recovery alerts.

## Collect evidence for the outage window

On oldmac, from this repo:

```bash
sudo GYMBOO_COMPOSE_DIR="$PWD/docker" \
  bash deploy/oldmac/collect-outage-evidence.sh \
  "2026-12-28 22:25:00" "2026-12-29 17:00:00" \
  "$HOME/gymboo-outage-evidence.txt"
```

The script writes one file with journalctl for docker/tailscaled, Compose/container restart counts, exit codes and OOM flags, `last -x`, suspend/resume and lid settings, current health probes, and `tailscale serve status`. It does not change the running stack.

## Install resilience

These commands assume the repo lives at `/opt/gymboo`. Adjust `GYMBOO_COMPOSE_DIR` if Compose is started from another directory.

```bash
sudo mkdir -p /opt/gymboo
# copy or clone this repo to /opt/gymboo first
cd /opt/gymboo

# Keep the published port on loopback; Tailscale Serve is the off-box path.
docker compose -f docker/docker-compose.prod.yml \
  -f deploy/oldmac/docker-compose.oldmac.yml up -d

sudo GYMBOO_COMPOSE_DIR=/opt/gymboo/docker \
  GYMBOO_COMPOSE_OVERRIDE=/opt/gymboo/deploy/oldmac/docker-compose.oldmac.yml \
  bash deploy/oldmac/install.sh
```

`install.sh`:

- copies scripts to `/usr/local/lib/gymboo`
- writes `/etc/gymboo/watchdog.env` if it does not exist (mode 600)
- installs logind drop-in `HandleLidSwitch=ignore` and masks sleep/suspend/hibernate
- enables `gymboo-compose.service` (`Restart=on-failure`)
- enables `gymboo-tailscale-serve.service`, which re-applies `tailscale serve --bg --https=8443 http://127.0.0.1:3004`
- enables `gymboo-mcp-watchdog.timer` every 30 seconds

It does not start Compose or Tailscale Serve unless `GYMBOO_INSTALL_START=1`. After install:

```bash
sudo systemctl start gymboo-compose.service gymboo-tailscale-serve.service
sudo systemctl status gymboo-mcp-watchdog.timer --no-pager
curl -fsS http://127.0.0.1:3004/api/health
curl -sS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:3004/mcp
```

`GET /mcp/health` returns `{"status":"UP","mcp":true}` on a server image built from this change. Until that image is running, the watchdog treats `GET /mcp` answering `401` or `405` as alive.

### Alerts

Edit `/etc/gymboo/watchdog.env` on the host. Do not commit that file.

```bash
sudoedit /etc/gymboo/watchdog.env
```

Set one or both of:

- `GYMBOO_NTFY_TOPIC` or `GYMBOO_NTFY_URL`
- `GYMBOO_ALERT_WEBHOOK_URL`

The watchdog alerts when MCP stays down after `GYMBOO_FAIL_THRESHOLD` failed probes (default 3) and again on recovery. Repeat down alerts are limited to one per `GYMBOO_ALERT_REPEAT_SECONDS` (default 3600).

Send a test alert:

```bash
sudo bash -c 'set -a; source /etc/gymboo/watchdog.env; set +a; /usr/local/lib/gymboo/alert.sh down "manual test"'
```

## Health checking and recovery

- Database: Compose `pg_isready` healthcheck (already present).
- Server: Compose healthcheck hits `/api/health/ready`.
- Frontend: Compose healthcheck hits `/api/health` through nginx, so a live SPA with a dead backend is unhealthy.
- Watchdog: probes `/mcp/health` (or `GET /mcp`), `/api/health`, and `/api/health/ready` on `127.0.0.1:3004`, optionally the public Tailscale URL, and `tailscale serve status`. After N local failures it restarts unhealthy containers and brings Compose up. A public-only failure re-applies Tailscale Serve and alerts; it does not restart containers.

Docker `restart: always` already recovers a crashed container. It does not restart a hung process that still looks running; the watchdog covers that case.

## Rollback

```bash
sudo bash /opt/gymboo/deploy/oldmac/rollback.sh
```

Rollback disables and removes the systemd units, logind drop-in, and `/usr/local/lib/gymboo`. It unmasks sleep targets. It leaves the Compose stack, database volume, and `/etc/gymboo/watchdog.env` in place.

To drop the loopback-only port overlay and return to the stock Compose publish:

```bash
cd /opt/gymboo
docker compose -f docker/docker-compose.prod.yml up -d
```

To turn Tailscale Serve off:

```bash
sudo tailscale serve --https=8443 off
```

## What this covers

Covered after install:

- App container crash (`restart: always` plus Compose systemd unit)
- Hung MCP/API process (HTTP probe timeout, then restart)
- Database container down or unhealthy (restart db, then server)
- Tailscale Serve config missing after reboot (systemd unit plus watchdog re-apply)
- Laptop lid close / idle suspend (logind ignore + masked sleep targets)
- Silent downtime (ntfy or webhook on down and recovery)

Not covered:

- The laptop losing power, or Ubuntu not booting
- Tailscale control-plane or home WAN outage (the public probe fails, but restarting local containers will not restore the tailnet)
- Disk full, filesystem corruption, or a deleted database volume
- A bad deploy, expired TLS on a different proxy, or an MCP client using a revoked API key
- Google Health or another scheduled job wedging only that job while HTTP still answers
- Root cause of the 2026-12-28 outage, until the evidence file is collected on oldmac
