# Repo map

## Surfaces

| Surface | Path | Served by |
|---|---|---|
| LAN web root | `html/` | `stcwinutils-nginx`, port 8088; gateway `/stc/*` on port 80 |
| Tailscale web root | `stcwinutils-remote/` | `stcwinutils-nginx-remote`, port 8089; gateway Host route |
| Installer depot | `<apps-root>` | nginx `/tools` → `<tools-root>` |
| Office source/ISO | `office/` → `<apps-root>/Documents` | monthly cron |
| Host glue | `/etc/cron.d/*`, Samba, systemd | `install_cron.sh`, `ensure-host-persistence.sh` |

## Data flow

```
appstore.py update
  catalog (html/applications.json)
    -> resolve_app(kind)          GitHub/API/site lookup, cached in .cache/
    -> evaluate vs manifest.json  current / update / missing / failed
    -> audit_live                 docker stc-osslsigncode:latest
    -> download_to_staging        <staging-root>
    -> verify_file                hash + magic + Authenticode
    -> promote_file               atomic move + backup under <backup-root>
    -> write_status               html/updater-status.json (+ remote copy)
  manifest.json updated, applications.json Url/version refreshed
```

Client: `win` → `launcher.ps1` → `stcwinutils.ps1` (WPF) or `modules/menu.ps1`
(text). App install uses `modules/install-common.ps1`; tweaks use
`modules/tweaks-engine.ps1`.

## Ownership

| Behavior | File |
|---|---|
| Catalog schema, resolution, promotion, status | `appstore.py` |
| Winget ID resolution | `winget_resolver.py` |
| CTT catalog import | `tools/ctt_import.py` |
| WPF UI, install jobs, SMB mount | `html/stcwinutils.ps1` |
| Bootstrap/entry | `html/launcher.ps1`, `html/win` |
| Package install helpers | `html/modules/install-common.ps1` |
| Menu fallback / package flow | `modules/menu.ps1`, `modules/installers.ps1` |
| Tweaks | `modules/tweaks.ps1`, `modules/tweaks-engine.ps1` |
| Deploy/schedule/host | `docker-compose.yml`, `install_cron.sh`, `ensure-host-persistence.sh` |
| PXE | `iventoy-wait-lan.sh` + compose |
| Office ISO | `office/refresh-office.sh` |
| Gateway routes | `gateway/ensure-gateway-route.py` |

## Generated or machine-owned

`html/updater-status.json` (both trees), `.cache/`, `manifest.json` (regenerate,
never hand-edit), `__pycache__/`, `office/cache|download|odt`, `logs/`, `backups/`,
`appstore.lock`.

## Cheap questions → commands

```bash
# which apps lack a URL, or duplicate a File?
jq -r 'to_entries[]|.key as $c|.value[]|select(.Type!="winget")|select(has("Url")|not)|"\($c)/\(.File)"' html/applications.json

# one app across catalog + manifest + status
jq -c '.Browsers[]|select(.Name=="Brave Browser")' html/applications.json
jq -c '.apps["Browsers/Brave.exe"]' manifest.json
jq -c '.apps[]|select(.name=="Brave Browser")' html/updater-status.json

# container/port truth
docker ps --format '{{.Names}} {{.Status}}'
```
