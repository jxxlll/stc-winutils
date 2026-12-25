# Host reference

## Compose

| Service | Ports | Mounts |
|---|---|---|
| `winutils-nginx` | 8088→80 | `./html:ro`, `<tools-root>:/usr/share/nginx/tools:ro`, `./html/default.conf` |
| `winutils-nginx-remote` | 8089→80 | `./stcwinutils-remote:ro`, same tools mount, own `default.conf` |
| `winutils-nginx-dev` | 8092→80 (profile `dev`) | `../stcwinutils-dev/html:ro`, same tools mount, dev `default.conf` |
| `iventoy` | host network | `iventoy-wait-lan.sh` entrypoint, ISO/data volumes |

`docker compose config -q` is the cheap syntax/merge check. Static files are
bind-mounted, so only `default.conf` changes require `nginx -s reload`.

## Gateway (port 80)

`gateway/ensure-gateway-route.py` registers `/stc/*` through the ZimaOS routes
API and injects an exact `/win` route into the running Caddy config (tagged with
`@id`, idempotent). Host-routed requests for the Tailscale address go to the
remote tree on 8089; everything else uses the LAN tree. If `/win` works but
`/stc/...` does not (or vice versa), inspect gateway routes before nginx.

## Cron (dillon's dcron)

`/etc/cron.d/stcwinutils`:

```
15 3 */3 * * <repo-root>/run_updater.sh
@reboot      <repo-root>/ensure-host-persistence.sh
17 * * * *   <repo-root>/ensure-host-persistence.sh
```

`/etc/cron.d/stcwinutils-office`:

```
30 4 1 * * <repo-root>/office/refresh-office.sh >> …/logs/office-refresh.log 2>&1
```

Invariants: no user field, no `VAR=value` lines, absolute paths, scripts set
`PATH`/`HOME`, jobs run as root. dcron may only read `/etc/cron.d` at startup on
ZimaOS, hence `install_cron.sh` restarts it after a change. `--check` exits 10
when the installed files differ.

## Persistence

`ensure-host-persistence.sh` (boot + hourly) restores: cron files, Samba share
config and VFS overrides, `stc-samba-shares` path/service/timer units, the
`smb.service` `ExecStartPost` drop-in, executable bits, and a running dcron.
It only writes when content differs.

## Samba

CasaOS regenerates `/etc/samba/casa.<user>.conf`. Guest sessions run as `nobody`,
so `casa.nobody.conf` must exist or `\\server\` enumerates nothing (error 53).
`[<tools-share>]` is only generated for the real account, so
`samba-guest-shares.sh` re-adds it for guest/users and keeps `BACKUP DATA`
restricted. Idempotent; safe to run every hour via the drop-in.

## iVentoy

Host networking; waits (up to `WAIT_LAN_TIMEOUT=600`) for a default route before
starting so it binds `eth0` rather than `docker0`. Health: `http://localhost:26000/`.
Proxy DHCP on UDP/67 is owned by libvirt's dnsmasq — do not start another DHCP
server. Keep the DHCP reservation for the `eth0` MAC (`a8:a1:59:00:01:93` →
`<lan-ip>`), because auto-start reuses the saved config IP.

## Office ISO

`office/refresh-office.sh` runs ODT in a pinned Wine container, reuses an existing
ISO when the build is unchanged, keeps two ISOs/builds, verifies contents, writes
SHA-256, atomically repoints `Microsoft.Office.LTSC.2024.iso`, then reloads both
nginx containers. `--check` reports state without downloading. `office/cache` is
2.9 GB — never scan, copy, or git-add it.

## Health checks (safe)

```bash
python3 .opencode/skills/stc-project/scripts/probe.py
docker ps --format '{{.Names}}\t{{.Status}}'
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8088/
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8089/
<repo-root>/install_cron.sh --check; echo $?
```

## Triage

| Symptom | First check |
|---|---|
| `\\<lan-host>` root empty, shares work | `casa.nobody.conf` exists? run `samba-guest-shares.sh`, check `logs/persistence.log` |
| wrong settings.json served | gateway host route, `probe.py` trees, `settings.json` per tree |
| updater stopped running | `/etc/cron.d/stcwinutils`, `logs/cron.log`, `appstore.lock` stale |
| iVentoy on wrong interface | `docker logs iventoy`, `ip route`, restart after `eth0` is up |
| Office ISO unchanged | `office/refresh-office.sh --check`, build dir mtimes |
| 502 from nginx | `docker ps`, `/tools` mount, `nginx -t` |

## Rollback

Code: `git restore -- <file>` or `cp backups/pre-<slug>-<ts>/<path> <path>`.
Updater: `appstore.py rollback --app <name> --list`. Host config: the persistence
script rewrites the canonical versions on the next hourly run.
