# STC WinUtils

**Version 1.0.0** — Initial public release · [Changelog](CHANGELOG.md)

A self-hosted Windows technician toolkit: a PowerShell/WPF launcher, a local
installer depot, a Python updater, and two nginx web roots served from Docker.
It is designed for a small Linux host (a NAS, mini PC, or lab server) that
serves installers and repair tools to Windows clients over LAN and, optionally,
a VPN or mesh network.

The repository contains **no installer binaries and no host-specific values**.
A setup wizard writes a local `.env`, renders the two deployment trees, starts
the containers, and installs the schedule.

## Features

- **Windows client UI** — WPF launcher with app packages, tweaks, hardware
  stress tools, driver tools, and SMB quick-mount buttons.
- **Local installer mirror** — every catalog app can be installed from the
  server, with winget as the fallback.
- **Verified updates** — Authenticode signature checks, SHA-256 manifest,
  staging, atomic promotion, and rollback.
- **Two deployment trees** — `html/` for LAN clients and
  `stcwinutils-remote/` for VPN/mesh clients, each with its own generated
  `settings.json` and bootstrap.
- **Three cache profiles** — curated, winget-only, or full offline.
- **Optional host integrations** — CasaOS/ZimaOS Samba share repair, a Caddy
  gateway route for port-80 bootstraps, iVentoy PXE, and a monthly Microsoft
  Office LTSC 2024 ISO refresh.
- **AI workflow included** — the `.opencode` skills, probes, and verification
  scripts are part of the repository.

## Requirements

- Linux x86_64 with Docker Engine and Docker Compose v2.
- Python 3.10 or newer (standard library only for the setup/updater tools).
- `curl`, `flock`, and `sha256sum` for the updater and Office refresh.
- Optional: Samba, systemd or cron, CasaOS/ZimaOS, iVentoy, `xorriso`.
- Root (or passwordless sudo) only for the schedule and host units.

## Quick start

```bash
git clone https://github.com/<your-account>/stcwinutils.git
cd stcwinutils

./setup.sh                 # interactive: values, then confirm
# or, after editing .env:
./setup.sh --apply         # non-interactive re-apply
```

The wizard:

1. writes `.env` (mode 0600),
2. creates the depot/staging/backup directories,
3. renders `html/settings.json`, `html/win`, and the remote equivalents,
4. applies the selected cache profile to both catalogs,
5. starts the nginx containers (and iVentoy when enabled),
6. installs the cron/systemd schedule and host self-heal units,
7. runs a read-only doctor and prints the result.

Open the web root at `http://<lan-ip>:8088/`, or bootstrap a Windows client:

```powershell
Set-ExecutionPolicy Bypass -Scope Process -Force
irm http://<lan-ip>:8088/win | iex
```

If a port-80 gateway is configured, the same bootstrap is available at
`http://<gateway-host>/win`.

## Setup wizard

```bash
./setup.sh --doctor                                  # read-only health checks
./setup.sh --render                                  # re-render generated files
./setup.sh --profile full-offline --apply            # apply a cache profile
./setup.sh --set STC_LAN_IP=10.0.0.10 --apply        # override one value
./setup.sh --lan-ip 10.0.0.10 --lan-port 8088 --apply
./setup.sh --non-interactive --apply                 # use .env as-is
```

Useful flags: `--dry-run`, `--no-containers`, `--no-scheduler`,
`--no-host-integration`, `--download`, `--json`, and repeatable
`--set KEY=VALUE`.

The generated `.env` is ignored by git.  Start from `.env.example` if you want
to configure the host by hand; the key names are documented in
[docs/setup.md](docs/setup.md).

## Cache profiles

The profile controls the `Cache` flag on every catalog entry and therefore what
the updater keeps on disk.

| Profile | Local installers | Best for |
|---|---|---|
| `curated` (default) | Hand-tuned apps plus the `catalog/curated.json` winget subset (about 63 in the shipped catalog) | Most hosts: small depot, fast setup |
| `winget` | None; every app is installed from winget on the client | Very small hosts or clients with reliable internet |
| `full-offline` | Every app with a resolvable installer (about 238; `msstore:` and unresolved entries stay winget-only) | Labs and air-gapped networks |

```bash
python3 appstore.py profile --set curated --apply
python3 appstore.py profile --set full-offline --apply --download --reconcile
```

`--download` performs the actual downloads and `--reconcile` keeps `Cache: true`
only for files that exist.  Full offline mode can be large; check free space in
`STC_APPS_ROOT` first.

See [docs/cache-profiles.md](docs/cache-profiles.md) for details.

## How it fits together

```
Windows client
  └─ irm /win | iex
       └─ nginx :8088 (LAN tree) ── settings.json, modules/, tools/Apps
       └─ nginx :8089 (remote tree, optional)

Linux host
  ├─ appstore.py ── resolves versions, downloads to staging,
  │                 verifies signatures, promotes to STC_APPS_ROOT
  ├─ winget_resolver.py ── installer metadata from microsoft/winget-pkgs
  ├─ tools/render_config.py ── .env -> settings.json + win
  ├─ install_cron.sh / install_systemd.sh ── schedule
  ├─ ensure-host-persistence.sh ── restore cron/Samba/gateway units
  ├─ gateway/ensure-gateway-route.py ── optional Caddy /win route
  └─ office/refresh-office.sh ── optional ODT + ISO build
```

The two web roots are intentionally separate: a client that can reach the
remote address receives the remote `settings.json` (remote SMB host), while LAN
clients keep the LAN tree.  Both trees carry the same catalog.

## Installer depot

```
$STC_APPS_ROOT/<Category>/<File>
$STC_STAGING_ROOT/            # in-progress downloads
$STC_BACKUP_ROOT/<Category>/  # previous versions
```

`manifest.json` is generated runtime state and is ignored by git.  Rebuild it
from an existing depot with:

```bash
python3 appstore.py baseline --no-network
```

The updater runs read-only until `--apply` is passed:

```bash
python3 appstore.py check                 # compare with upstream
python3 appstore.py update                # plan only
python3 appstore.py update --apply        # download, verify, promote
python3 appstore.py rollback --app 7zip.7zip --list
```

## Optional integrations

- **CasaOS/ZimaOS Samba repair** — set `STC_SAMBA_ENABLED=true`; the
  `samba-guest-shares.sh` script restores guest/user share configs after CasaOS
  regenerates them.  See [docs/zimaos.md](docs/zimaos.md).
- **Caddy/ZimaOS gateway** — set `STC_GATEWAY_ENABLED=true`; the setup installs
  a timer that keeps the exact `/win` and remote `/stc/*` routes registered.
- **iVentoy** — set `STC_IVENTOY_ENABLED=true`; the compose profile starts the
  PXE container with the configured ISO/data directories.
- **Office LTSC 2024** — set `STC_OFFICE_ENABLED=true`; see
  [office/README.md](office/README.md).  The ISO is built locally from
  Microsoft's CDN and is never committed.

## Development

```bash
git config core.hooksPath .githooks     # enable the leak-scan pre-commit hook
python3 tools/leak_scan.py              # scan tracked files
python3 -m unittest discover -s tests -v
python3 .opencode/skills/stc-verify/scripts/verify.py --offline --all --level 2
```

CI runs the same offline verification, the leak scan, unit tests, and a
disposable render from `.env.example`.  The full `verify.py --all` (or
`--level 3`) additionally checks compose, nginx, and live HTTP on a deployed
host.

## Security notes

- Installer binaries are not part of this repository.  Downloaded files are
  signature-checked before promotion; unsigned apps are explicitly marked in
  the catalog.
- `.env`, rendered `settings.json`/`win`, `manifest.json`, logs, caches, and
  build output are ignored by git.
- `tools/leak_scan.py` rejects the deployment identifiers used during
  development and any host/path values found in a local `.env`.  The
  pre-commit hook and CI run the same scan.
- The web roots expose an installer depot.  Do not put them on the public
  internet without a reverse proxy, authentication, and TLS.  A VPN or mesh
  network is the intended remote access path.

## License

MIT — see [LICENSE](LICENSE).  Third-party components and catalog data are
listed in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
