# Architecture — live deployment

STC WinUtils **1.0.0** · snapshot taken **2026-12-19** (host time WIB, UTC+7) ·
`main` @ `6951c92`.

This is the ops handbook for the deployment that is actually running on the
host, not a generic project overview. Host-specific addresses, mount paths,
share names and account names are shown as placeholders (`<apps-root>`,
`<lan-ip>`, …) so the file stays safe to commit; the real values live in `.env`
on the host (`tools/leak_scan.py` checks this file).

## 1. Topology

```
Windows client (PowerShell 5.1 + WPF)
  irm http://<lan-ip>:8088/win | iex       LAN tree, direct port
  irm http://<gateway-host>/win | iex      Caddy gateway :80, exact /win route
  irm http://<remote-ip>:8089/win | iex    remote/VPN tree (optional)
      |
      v
+---------------------------- Linux host ---------------------------------+
| zimaos-gateway (Caddy) :80                                             |
|   /win    -> 127.0.0.1:8088   exact route, injected via admin socket    |
|   /stc/*  -> 127.0.0.1:8088   prefix route (host route -> :8089 only    |
|                                when remote gateway hosts are set)       |
|                                                                         |
| stcwinutils-nginx         :8088  -> ./html                  (LAN)       |
| stcwinutils-nginx-remote  :8089  -> ./stcwinutils-remote    (VPN)       |
| stcwinutils-nginx-dev     :8092  -> ../stcwinutils-dev/html (dev)       |
|   /tools/ and /stc/tools/ -> <apps-root> (read-only, autoindex)         |
|                                                                         |
| iventoy  (host network, :26000, privileged, compose profile iventoy)    |
|   <iventoy-dir>/{iso,data}; entrypoint iventoy-wait-lan.sh              |
+-------------------------------------------------------------------------+
```

Containers observed running (`docker ps`, 2026-12-19): `stcwinutils-nginx`,
`stcwinutils-nginx-remote`, `iventoy` (healthy). The gateway is the host's
`zimaos-gateway` process listening on `:80`.

## 2. Components on this host

| Component | Runtime / trigger | Serves / writes | Role |
|---|---|---|---|
| LAN web root | `stcwinutils-nginx` (`nginx:alpine`, `restart: unless-stopped`) | `./html` → `:8088` | `/win`, `launcher.ps1`, `stcwinutils.ps1`, modules, catalog, settings, tweaks, Assets |
| Remote web root | `stcwinutils-nginx-remote` (compose profile `remote`) | `./stcwinutils-remote` → `:8089` | Same catalog/modules with remote-first endpoint files |
| Dev web root | `stcwinutils-nginx-dev` (compose profile `dev`, `restart: unless-stopped`) | `../stcwinutils-dev/html` → `:8092` | Git worktree on branch `dev`; preview only, own host route + local DNS A record |
| Gateway route | `gateway/ensure-gateway-route.py` via systemd timer every 60 s | Caddy admin socket, gateway routes API | Idempotent `/win` exact route + `/stc/*` prefix; reloads safe |
| PXE | `iventoy` container, host network | `:26000`, `<iventoy-dir>` | Auto-start PXE after waiting up to 600 s for LAN |
| Depot | `<apps-root>/<Category>/<File>` | nginx `/tools/` | 204 files, 297 GB; staging empty; backups 7.1 GB |
| Updater | `appstore.py` via cron | `<apps-root>`, `<staging-root>`, `<backup-root>`, `manifest.json`, catalogs, status files | Resolve, verify, promote, roll back |
| Signature verifier | `docker run --network none stc-osslsigncode:latest` | — | Authenticode + timestamp check |
| Samba repair | `samba-guest-shares.sh` via `.timer` (60 s) + `.path` (`/etc/samba`) + `smb.service` `ExecStartPost` drop-in | `/etc/samba/casa.*.conf`, `stcwinutils-shares.conf` | Restore guest/user configs and tuning after CasaOS regeneration |
| Persistence | `ensure-host-persistence.sh` hourly (`:17`) + `@reboot` | cron files, Samba units, gateway unit, drop-in, exec bits | Self-heal host glue; idempotent (logs `changed=0`) |
| Office LTSC | `office/refresh-office.sh` monthly | `office/cache`, `office/build`, `<office-out>` | ODT download in Wine container → xorriso ISO → stable symlink |
| AI workflow | `.opencode/` + `AGENTS.md` + scripts | `.cache/`, `backups/` | Probe, edit, verify, ship contract |

## 3. Disk layout (this deployment)

| Path (placeholder) | Content | Observed |
|---|---|---|
| `<repo-root>` | Repo + runtime state (`logs/`, `.cache/`, `backups/`, `office/`) | on the 98 GB system disk (75 GB free) |
| `<apps-root>/<Category>/<File>` | Verified installers served at `/tools/Apps/...` | 204 files, 297 GB |
| `<staging-root>` | In-progress `.part` downloads | empty |
| `<backup-root>/<Category>/<file>.<ts>.<sha8>` | Previous versions for rollback | 7.1 GB |
| `<iventoy-dir>/{iso,data}` | PXE images and data | shared data disk |
| `<office-out>` | Versioned Office ISOs + stable `.iso` symlink + `.sha256` | 2 × LTSC 2024 ISO + Office 2021 folder |
| data disk | Holds `<apps-root>`, staging, backups, iVentoy, Office output | 1.9 TB, 48% used, 986 GB free |

`<apps-root>` also contains one unmanaged `#`-prefixed directory of 283 GB
(about 95% of the depot size) that is not referenced by the catalog — see
section 8.

## 4. Windows client path

```
/win  (rendered from templates/win.template; LAN and remote variants)
  -> launcher.ps1
       -> stcwinutils.ps1   WPF UI (126 KB, UTF-8 BOM)
       -> modules/menu.ps1  text fallback
```

- Shared modules: `install-common.ps1`, `installers.ps1`, `menu.ps1`,
  `tweaks.ps1`, `tweaks-engine.ps1`; data: `applications.json` (152 KB JSON in
  both trees, byte-identical), `tweaks.json`, `tweak-presets.json`,
  `packages.json`, `inputXML.xaml`, `Assets/`, `StcAppItem.dll`.
- `settings.json` is generated per tree from `.env` by
  `tools/render_config.py` (`stc_config.py`): base/fallback URLs, SMB hosts and
  alias, SMB/account user, share names, cache profile, User-Agent. UTF-8 BOM,
  gitignored.
- Catalog: **240 apps in 10 categories** (Browsers 15, Documents 17,
  Communication 18, Media 22, Utilities 53, Diagnostics 24, Development 43,
  Microsoft 19, Self-hosted 12, Gaming 17). `Cache: true` marks the curated
  locally mirrored subset; the rest (177 entries) install from `WingetId` on the
  client.
- Image installs offline-first from `/tools/Apps/<Category>/<File>`; winget is
  the fallback for catalog-only apps.
- Two-tree contract (`verify.py`): shared files must be byte-identical
  (`applications.json`, `tweaks.json`, `tweak-presets.json`, `packages.json`,
  `inputXML.xaml`, `default.conf`, `StcAppItem.dll`,
  `modules/install-common.ps1`, `modules/tweaks-engine.ps1`); endpoint-only
  differences are allowed in `settings.json`, `stcwinutils.ps1`, `win`,
  `launcher.ps1`, `modules/{installers,menu,tweaks}.ps1` with masked code
  multisets matching; `updater-status.json` is generated and never compared.
- PS 5.1 only (no `??`, `?.`, ternary, `-Parallel`); `stcwinutils.ps1` keeps its
  BOM, modules/`win`/`launcher.ps1` must not gain one.

## 5. Updater and depot flow

```
run_updater.sh  (cron)
  -> nice -n 10 [ionice -c2 -n7] python3 appstore.py update --apply
       flock appstore.lock
       catalog: html/applications.json (synced copy in remote tree)
         resolve_app   -> static URL / GitHub / vendor API / winget manifest
         evaluate      -> compare against manifest.json (etag, last-modified,
                          size, sha256, version)
         download      -> <staging-root>/<Category>/<file>.part
         verify_file   -> SHA-256 if known
                          + stc-osslsigncode:latest verify -ignore-crl, no network
                          requires "Signature verification: ok" AND
                          "Timestamp Server Signature verification: ok"
                          (Verify.Signature: required | none; archives/ISOs
                           checked by SHA-256 only)
         promote_file  -> backup old file under <backup-root>
                          atomic move into <apps-root>
                          update manifest.json (sha256, size, version, publisher,
                          verified_at, history)
                          refresh catalog Url/version
         write_status  -> html/updater-status.json + remote copy (identical)
```

- `manifest.json`: schema 1, 66 entries, created 2026-11-06T17:21:45Z,
  updated 2026-12-17T20:19:42Z. Rebuild from disk with
  `appstore.py baseline --no-network`.
- Last run: 2026-12-17T20:15:01Z → 20:19:47Z (286.4 s), `ok: false`,
  summary **total 240 · updated 14 · current 45 · manual 3 · winget 177 ·
  failed 1 · missing 0**. Current 45 = 32 signature `ok` + 13 marked
  `unsigned` by catalog policy. Updated 14 included Brave, Chrome, Firefox,
  EA App.
- Signature trust store: `docker/certs/extra-roots.pem` (15 roots: Microsoft
  code-signing/timestamp roots 2010–2020, GlobalSign Code Signing Root R45,
  Sectigo Public Code Signing Root R46, DigiCert CS ECC/RSA4096 Root G5) baked
  into `stc-osslsigncode:latest` by `docker/osslsigncode.Dockerfile`
  (`update-ca-certificates`). Image is ~6 weeks old.
- Commands: `check`, `download`, `verify`, `baseline`, `update`, `rollback`,
  `profile`, `status`. Mutating ones take `appstore.lock`; `check` and plan
  `update` are read-only.
- Logs: `logs/appstore.log` (Python logger, rotated by the engine),
  `logs/cron.log` (wrapper pre-log, tracebacks, exit line), `.cache/` for HTTP
  and winget responses.

## 6. Schedule and host glue

Cron is dillon's cron on ZimaOS: `/etc/cron.d` entries have **no user field**,
run as root, and scripts set their own `PATH`/`HOME` (`.env`: scheduler `cron`).

| File | Schedule | Command | Observed |
|---|---|---|---|
| `/etc/cron.d/stcwinutils` | `15 3 */3 * *` (every 3 days, 03:15 local) | `run_updater.sh` | runs Nov 21/24/27/30, Dec 3/6/9/12/15/18; last Dec 18 03:15:01 → 03:19:47 WIB; next 2026-12-21 03:15 |
| `/etc/cron.d/stcwinutils` | `17 * * * *` + `@reboot` | `ensure-host-persistence.sh` | logs `self-heal complete (changed=0, scheduler=cron)` hourly in `logs/persistence.log` |
| `/etc/cron.d/stcwinutils-office` | `30 4 1 * *` (monthly) | `office/refresh-office.sh` | last run Dec 1 04:30 WIB **failed** (section 7) |
| `stc-samba-shares.timer` + `.path` | boot + 20 s, every 60 s, and on `/etc/samba` change | `samba-guest-shares.sh` | active; `flock /run/stc-samba-shares.lock`; `smbd`/`nmbd` running |
| `stcwinutils-gateway-route.timer` | boot + 30 s, every 60 s | `gateway/ensure-gateway-route.py` | active |

Persistence restores, when enabled: the cron files, Samba configs + tuning
overrides, the `stc-samba-shares` path/service/timer units, the `smb.service`
`ExecStartPost` drop-in, executable bits, and a running scheduler. Installs are
content-checked so unchanged hours do no writes (no inotify loop).

Office pipeline (`office/refresh-office.sh`, under `flock office/.refresh.lock`):
verify/download pinned ODT → `setup.exe /download` in Wine container for the
configured languages → pick newest complete build → reuse versioned ISO if
unchanged, else hardlink-stage and build with `xorriso` → verify media, write
versioned ISO + `.sha256`, atomically repoint the stable symlink → keep two
newest ISOs and builds → reload both nginx containers to flush
`open_file_cache`.

## 7. AI maintenance layer

- `AGENTS.md` contract: probe (`probe.py`, ≤12 lines) → load domain skill →
  slice-read large files → snapshot → surgical edit → `verify.py --changed` →
  short report. Hard boundaries: never run `update --apply`,
  `refresh-office.sh`, `install_cron.sh`, `ensure-host-persistence.sh` or
  `docker compose down` as tests; never hand-edit generated files; keep both
  trees in sync.
- `.opencode/skills/`: `stc-project` (map/probe), `stc-python`
  (appstore/catalog/winget references), `stc-powershell` (WPF/modules),
  `stc-ops` (host invariants), `stc-edit` (snapshot, encodings), `stc-verify`
  (impact matrix, verifier).
- Commands `/probe`, `/verify`, `/ship`; subagent `stc-verifier`; helpers
  `.opencode/lib/stc_repo.py`, `probe.py`, `verify.py`, `snapshot.sh`,
  `q.sh` (noisy commands → exit code + tail, full log in `.cache/q/`).
- `verify.py` tiers: T0 syntax, T1 invariants (catalog schema/uniqueness,
  manifest↔disk, two-tree sync, BOM/encoding), T2 unit tests
  (`tests/test_appstore.py`), T3 integration (`compose config`, `nginx -t`,
  HTTP smoke), T4 live (manual, opt-in). Last full run: scope `all`, level 3,
  2026-12-19 12:14 WIB — **14/14 PASS** (py/json/sh/ps/xml syntax,
  skill-frontmatter, catalog-schema, catalog-sync, manifest, encoding, unit,
  compose, nginx-conf, http-smoke); log in `.cache/verify/`.
- Commit safety: `tools/leak_scan.py` rejects deployment identifiers and
  host/path values from `.env`; `.githooks/pre-commit` runs it staged; CI
  `.github/workflows/verify.yml` runs offline verify, leak scan, unit tests and
  a disposable render. Docs: `docs/ai-workflow.md`, `docs/setup.md`,
  `docs/cache-profiles.md`, `docs/zimaos.md`, `office/README.md`.

## 8. Generated and runtime state ownership

| Path | Writer | Notes |
|---|---|---|
| `.env` | `setup.sh` / operator | mode 0600, gitignored, scanned by leak checker |
| `html/settings.json`, `stcwinutils-remote/settings.json` | `tools/render_config.py` | from `.env`, UTF-8 BOM |
| `html/win`, `stcwinutils-remote/win` | `tools/render_config.py` | from `templates/win.template` |
| `html/updater-status.json`, `stcwinutils-remote/updater-status.json` | `appstore.py` | identical copies, 60,253 B each at snapshot |
| `manifest.json` | `appstore.py` | rebuild with `baseline`; never hand-edit |
| `appstore.lock` | `flock` in `appstore.py` | exclusive mutating lock |
| `logs/`, `.cache/`, `backups/` | scripts / agents | runtime output; `backups/pre-*` snapshots |
| `office/{cache,download,odt,build,state,logs}`, `office/.refresh.lock` | Office refresh / build | `office/state/last-refresh.json` is the success marker |

## 9. Health snapshot (verified 2026-12-19 ~21:20 WIB)

- **HTTP**: `:8088/win` 200 `text/plain` 12,875 B · `:8088/settings.json` 200 ·
  `:8088/applications.json` 200 151,756 B · `:8088/tools/Apps/` 200 autoindex ·
  `:8089/win` 200 12,887 B · gateway `:80/win` 200 · gateway `/stc/settings.json`
  200.
- **Containers**: nginx LAN up, nginx remote up, iVentoy up (healthy). Samba
  `smbd`/`nmbd` running. Timers `stc-samba-shares.timer` and
  `stcwinutils-gateway-route.timer` active. Persistence: `changed=0`, hourly.
- **Catalog/depot**: 240 apps / 10 categories, schema ok, 0 duplicates; trees
  synced (identical 9/9, endpoint 7/7). Manifest 66 entries. Depot disk 48%
  used.
- **Verify**: `verify scope=all level=3` 14/14 PASS (2026-12-19 12:14 WIB).

### What works (live-verified)

- LAN, remote and gateway serving; `/tools` alias and autoindex.
- Updater pipeline for 239/240 apps: 14 updates promoted and verified on
  Dec 18, 45 current, 0 missing; SHA-256 + Authenticode + timestamp enforced;
  backups and rollback available; single-run lock.
- Self-healing Samba/gateway/cron integration via timers and hourly
  persistence.
- Two-tree sync, verification suite, leak scan and unit tests.
- iVentoy healthy; Office LTSC 2024 stable symlink resolves to a 3.66 GB ISO.

## 10. Everything broken (live-verified failures)

### B1 — NAPS2 update permanently fails on timestamp trust

- Status: `html/updater-status.json` `ok: false`, single failed entry
  `Documents/NAPS2Scanner.exe` — `signature has no verified timestamp`.
  `logs/appstore.log` shows the same failure in **10** consecutive runs since
  2026-11-21 03:16 WIB (last 2026-12-18 03:15:46).
- Reproduced with the downloaded `naps2-8.6.1-win-x64.exe` using the exact
  verifier invocation (`docker run --rm --network none … stc-osslsigncode:latest
  verify -in … -ignore-crl`): signer chain OK (NAPS2 → GlobalSign GCC R45 EV
  CodeSigning CA 2020 → GlobalSign Code Signing Root R45), **timestamp chain
  fails**: `Globalsign R45 TSA for CodeSign 202510` → `GlobalSign Offline R45
  Timestamping CA 2025` → **GlobalSign Timestamping Root R45** is not in the
  image trust store → `Timestamp Server Signature verification: failed`.
  `appstore.py:1146-1161` requires `Timestamp Server Signature verification:
  ok`, so the download is rejected (47.6 MB re-downloaded each run).
- Trust store gap: `docker/certs/extra-roots.pem` has 15 roots, all
  code-signing or Microsoft timestamp roots; no GlobalSign Timestamping Root
  R45. Image `stc-osslsigncode:latest` is ~6 weeks old.
- Blast radius: the deployed `<apps-root>/Documents/NAPS2Scanner.exe` is the
  older 2026-11-12 copy, which still verifies OK with the same command, so
  clients keep getting that version; 8.6.1 never promotes. No other app failed
  in the last run.

### B2 — Updater exit code hides app failures

- `logs/cron.log` records `Update finished (exit 0)` (Dec 18 03:19:47 WIB)
  while `updater-status.json` says `"ok": false`, `failed: 1`. `appstore.py
  update` returns 0 when individual apps fail (only `check`/`verify`/`baseline`
  propagate failure), and `run_updater.sh` forwards that status. Exit-code
  monitors and cron see success; only the status JSON is truthful.

### B3 — Office LTSC monthly refresh failed and state metadata drifted

- Last monthly run (Dec 1 04:30 WIB; `logs/office-refresh.log`,
  2026-11-30T21:30:01Z → 21:34:31Z) failed: ODT left
  `office/cache/Office/Data/16.0.17932.21140/stream.x64.x-none.dat` truncated at
  exactly **2,147,483,647 bytes** (2 GiB − 1); script logged `WARN: … has a
  truncated stream.x64.x-none.dat (2147483647 bytes); ignoring it`, `ERROR: no
  complete Office build was found in …`, `Office refresh failed (exit 1); the
  previous stable ISO was left in place`. Cache holds only build
  16.0.17932.21140 (en-us 330,900,197 B and id-id 109,040,609 B from Nov 21;
  x-none 2 GiB−1 from Dec 1 04:34).
- State drift: `<office-out>/Microsoft.Office.LTSC.2024.iso` symlink points to
  `Microsoft.Office.LTSC.2024.16.0.17932.20222.iso` (3,661,631,488 B, Dec 1
  01:02) and `.iso.sha256` = `00092b64…` (Dec 1 01:03), but
  `office/state/last-refresh.json` (mtime Nov 21 14:08) still claims `build
  16.0.17932.21140`, `iso …21140.iso`, `isoSha256 f244a912…`,
  `refreshedAt 2026-11-21T07:08:49Z`. The state file no longer describes the
  deployed ISO, and the 20222 build is not in the cache.
- Impact: January refresh will repeat the failure; clients still receive the
  Dec 1 20222 ISO through the stable name; anything reading
  `last-refresh.json` reports the wrong build.

### B4 — Unmanaged legacy directory inside `<apps-root>` (observation)

- `<apps-root>` contains a `#`-prefixed directory of **283 GB** (~95% of the
  297 GB depot) that is not referenced by the 240-entry catalog, yet is
  exposed by nginx autoindex under `/tools/Apps/`. Not a failure by itself —
  decide whether to keep serving it, catalog it, or move it out (ties into the
  gallery roadmap item below).

## 11. Next update

Roadmap (from the owner, 2026-12-19):

1. **Repair and tools cleanup & reorganization, and repopulating the repo** —
   tidy the depot/category layout, reorganize tool entries, repopulate
   missing/curated installers.
2. **Minor app-installer UI fixes** — small WPF client (`stcwinutils.ps1` /
   modules) polish.
3. **Handover button (one-click cleanups)** — single action in the client to
   clean up a machine for handover.
4. **New app gallery for the existing `#`-prefixed legacy directory** (283 GB
   of pre-staged installers outside the catalog). **Open decision:** host the
   gallery in the web UI (served page via nginx/gateway) or inside the WPF
   client.

Prerequisite fixes derived from the live failures (should land before or with
the next release):

- **P1 — Timestamp trust**: add GlobalSign Timestamping Root R45 (plus any
  companion TSA roots) to `docker/certs/extra-roots.pem`, rebuild
  `stc-osslsigncode:latest`, re-run `appstore.py update --apply` to promote
  NAPS2 8.6.1, and add a trust-store/verifier regression check.
- **P2 — Exit-code truth**: make `appstore.py update` (or a `--strict` mode
  used by `run_updater.sh`) exit non-zero when `failed > 0`, or have
  `run_updater.sh` read `updater-status.json` `ok`; align the `cron.log` line.
- **P3 — Office refresh**: fix the 2 GiB−1 truncation in the ODT download path
  and rewrite `last-refresh.json` from the deployed ISO/symlink; surface
  failure in health output.
- **P4 — Docs/hygiene**: README/CHANGELOG for the next version; keep this file
  as the single architecture reference.

## 12. Ops quick reference

```bash
# state and health (paths relative to <repo-root>)
python3 .opencode/skills/stc-project/scripts/probe.py          # <=12 lines of state
python3 appstore.py status                                      # last updater summary
docker ps; docker compose ps
tail -n 30 logs/cron.log logs/persistence.log logs/office-refresh.log

# verification
python3 .opencode/skills/stc-verify/scripts/verify.py --changed
python3 .opencode/skills/stc-verify/scripts/verify.py --all --level 3
python3 tools/leak_scan.py
python3 -m unittest discover -s tests -v
```

Evidence files: `logs/appstore.log`, `logs/cron.log`, `logs/persistence.log`,
`logs/office-refresh.log`, `html/updater-status.json` +
`stcwinutils-remote/updater-status.json`, `manifest.json`,
`office/state/last-refresh.json`, `.cache/verify/`.

## 13. Security boundaries

- Web roots are static file servers with no application-level auth; LAN/VPN
  only, gateway optional. `/tools/` exposes the depot (autoindex on).
- `.env` holds internal addresses, paths, share and account names: mode 0600,
  gitignored, scanned by the leak checker. This document uses placeholders.
- Installer signature verification is a supply-chain gate, not a sandbox;
  unsigned apps are explicitly marked in the catalog; archives/ISOs rely on
  SHA-256 integrity.
- SMB credentials are entered on the Windows client and stored by Windows, not
  here.
- Mutating maintenance commands (`update --apply`, `refresh-office.sh`,
  `install_cron.sh`, `ensure-host-persistence.sh`, `docker compose down`) are
  manual and gated on approval.
