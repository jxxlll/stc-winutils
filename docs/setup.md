# Setup and configuration

## First run

```bash
git clone https://github.com/<your-account>/stcwinutils.git
cd stcwinutils
./setup.sh
```

The wizard asks for the paths, addresses, shares, cache profile, scheduler, and
optional components.  It then writes `.env`, renders the two web roots, applies
the cache profile, starts containers, installs the schedule, and prints a
doctor report.

Nothing outside the directories you choose is written except the scheduler
files under `/etc/cron.d` or `/etc/systemd/system`.  The wizard is safe to
re-run: it keeps values from an existing `.env` as defaults.

## Minimal manual configuration

```bash
cp .env.example .env
$EDITOR .env
./setup.sh --apply
```

At minimum set:

| Variable | Meaning |
|---|---|
| `STC_BASE_DIR` | Repository/host base directory |
| `STC_DATA_DIR` | Parent of the installer depot |
| `STC_TOOLS_DIR` | Directory served at `/tools` |
| `STC_APPS_ROOT` | Installer depot (`.../Apps`) |
| `STC_LAN_IP` | Address clients use for the LAN tree |
| `STC_LAN_PORT` | LAN HTTP port (default 8088) |
| `STC_REMOTE_ENABLED` | Enable the second tree |
| `STC_REMOTE_IP` / `STC_REMOTE_PORT` | Remote address and port |

The wizard derives the staging, backup, iVentoy, and Office paths from
`STC_DATA_DIR` when you leave them blank.

## Applying changes

`tools/render_config.py` writes four files that are ignored by git:

- `html/settings.json`
- `html/win`
- `stcwinutils-remote/settings.json`
- `stcwinutils-remote/win`

Re-render after editing `.env`:

```bash
./setup.sh --render
# or
python3 tools/render_config.py --check
```

`--check` exits 1 when the generated files are stale and is safe for CI.

## Scheduler

The updater, the hourly self-heal job, and the optional Office refresh can run
under cron or systemd timers.

```bash
# cron (default; also works with dillon's cron on ZimaOS)
sudo install_cron.sh
sudo install_cron.sh --check

# systemd
STC_SCHEDULER=systemd ./setup.sh --apply
sudo install_systemd.sh --check
```

`ensure-host-persistence.sh` re-installs the selected schedule and restores
optional Samba/gateway units after a reboot or OS update.  It is idempotent and
is itself scheduled hourly.

## Containers

```bash
docker compose up -d
docker compose --profile remote up -d              # when STC_REMOTE_ENABLED=true
docker compose --profile iventoy up -d             # when STC_IVENTOY_ENABLED=true
docker compose --profile remote --profile iventoy up -d
docker compose ps
```

The remote nginx tree only starts under the `remote` profile, matching
`STC_REMOTE_ENABLED`.  On a host with the remote tree disabled, port 8089 stays
closed.

The compose file uses the values from `.env`:

- `STC_LAN_PORT` → LAN nginx
- `STC_REMOTE_PORT` → remote nginx
- `STC_TOOLS_DIR` → `/usr/share/nginx/tools` in both containers
- `STC_IVENTOY_DIR` → iVentoy ISO/data directories

Stop without deleting data:

```bash
docker compose down
```

## Remote tree

Set `STC_REMOTE_ENABLED=true` and provide `STC_REMOTE_IP` and
`STC_REMOTE_PORT`.  The remote tree gets its own `settings.json` with the remote
SMB host, so a client that reaches the remote address does not try to mount a
LAN-only share.

If you use a mesh VPN, put the remote address in `STC_REMOTE_IP` and
`STC_GATEWAY_REMOTE_HOSTS` (comma-separated when there are several names).

## Gateway (optional)

A Caddy/ZimaOS gateway can expose the bootstrap without a port:

```bash
STC_GATEWAY_ENABLED=true
STC_GATEWAY_HOST=files.example.lan
STC_GATEWAY_ADMIN_SOCKET=/run/caddy-admin.sock
STC_GATEWAY_URL=http://127.0.0.1
```

`./setup.sh --apply` installs a timer that runs
`gateway/ensure-gateway-route.py` every minute.  It registers `/stc/*` through
the gateway API and injects the exact `/win` route through the Caddy admin
socket.  On a host without that gateway, leave the feature disabled.

## Troubleshooting

| Symptom | Check |
|---|---|
| `settings.json` missing | `./setup.sh --render` |
| 404 from nginx | `docker compose ps`, mounts, `STC_TOOLS_DIR` |
| Remote tree not listening on 8089 | `STC_REMOTE_ENABLED=true`, then `./setup.sh --apply` (starts the `remote` profile) |
| Clients still see old values | `.env` changed? re-render; hard-refresh the client |
| Scheduler missing after update | `sudo ensure-host-persistence.sh` |
| Gateway route disappears | `sudo systemctl status stcwinutils-gateway-route.timer` |
| UAC prompt, then no window | Check `%TEMP%\stcwinutils\trace.log` and `%LOCALAPPDATA%\STCWinUtil\logs\ui-*.log`; delete `%TEMP%\stcwinutils` and rerun `/win` |
| Full-offline app still uses winget | run `appstore.py profile --set full-offline --apply --download --reconcile` |

Run `./setup.sh --doctor --json` for a machine-readable report.
