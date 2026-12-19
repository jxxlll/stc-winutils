---
name: STC Host Ops
description: >-
  Use for deployment and host concerns: docker compose services (nginx 8088/8089,
  iVentoy), gateway routes on port 80, ZimaOS dcron (/etc/cron.d), host
  persistence, Samba guest shares, Office LTSC ISO refresh, backups/rollback, and
  log triage. Contains safe read-only commands and the do-not-run list.
---

# Host operations

## Services

| Container | Port | Notes |
|---|---|---|
| `stcwinutils-nginx` | 8088 | serves `./html:ro`, `/tools` → `<tools-root>` |
| `stcwinutils-nginx-remote` | 8089 | serves `./stcwinutils-remote:ro` |
| `iventoy` | host net | PXE; must start after `eth0` has an address |

Status and smoke (safe):

```bash
docker ps --format '{{.Names}}\t{{.Status}}'
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8088/
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8089/
docker compose config -q
```

Deploy a web-root change (ask first):

```bash
docker exec stcwinutils-nginx nginx -s reload
docker exec stcwinutils-nginx-remote nginx -s reload
```

Static files are bind-mounted; `nginx -s reload` is only needed after editing
`default.conf`. No rebuild is required.

## Scheduling

- Jobs live in `/etc/cron.d/` (ZimaOS uses dillon's cron; `/var` is tmpfs).
  Entries have **no user field**, reject environment-assignment lines, and run as
  root — scripts set their own `PATH`/`HOME`.
- Install/refresh: `install_cron.sh` (`--check` exits 10 when out of date).
- `ensure-host-persistence.sh` restores cron, Samba, systemd units, and the
  guest-share config after a ZimaOS update/CasaOS regeneration; runs hourly.
- Office refresh: monthly, `office/refresh-office.sh`, log in `logs/office-refresh.log`.
- After editing `install_cron.sh` templates, run `install_cron.sh` and confirm
  `install_cron.sh --check` says up to date.

## Do not run as a test

`appstore.py update --apply`, `office/refresh-office.sh`, `install_cron.sh`,
`ensure-host-persistence.sh`, `samba-guest-shares.sh`, `docker compose down`,
`systemctl restart dcron`. Each mutates host or depot state and needs explicit
user approval plus a rollback plan.

## Logs and rollback

- `logs/appstore.log`, `logs/cron.log`, `logs/persistence.log`,
  `logs/office-refresh.log`, `.cache/q/*.log` (from `q.sh`).
- Code rollback: `git restore -- <file>` or `backups/pre-<slug>-<ts>/`.
- Installer rollback: `appstore.py rollback --app <name> --list`.
- Use `q.sh` for noisy commands: `q.sh -n 20 -- docker compose up -d`.

`references/host.md` — invariants, gateway/Samba/iVentoy details, health checks,
and per-symptom triage.
