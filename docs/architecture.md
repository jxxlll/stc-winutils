# Architecture

## Components

```
Windows client
  PowerShell 5.1 + WPF
  ├─ /win bootstrap
  ├─ /modules/*.ps1
  ├─ /applications.json + /packages.json
  ├─ /tools/Apps/<Category>/<File>
  └─ SMB quick mounts (optional)

Linux host
  ├─ nginx :8088  html/                  LAN tree
  ├─ nginx :8089  stcwinutils-remote/    remote tree (optional)
  ├─ appstore.py                          updater and depot manager
  ├─ winget_resolver.py                   manifest resolver
  ├─ tools/render_config.py               .env -> settings.json + win
  ├─ tools/setup_wizard.py                setup entry point
  ├─ install_cron.sh / install_systemd.sh schedule
  ├─ ensure-host-persistence.sh           self-heal
  ├─ gateway/ensure-gateway-route.py      optional Caddy integration
  └─ office/refresh-office.sh             optional Office ISO build
```

## Two web roots

The LAN and remote trees contain the same catalog and modules, but different
generated deployment files:

| File | LAN | Remote |
|---|---|---|
| `settings.json` | LAN base URL and SMB host | remote base URL and SMB host |
| `win` | LAN-first mirror order | remote-first mirror order |
| `stcwinutils.ps1` | shared code, settings loaded from JSON | same |
| `modules/*.ps1` | shared, no host literals | same |

`tools/render_config.py` reads `.env` through `stc_config.py` and writes the
four generated files.  They are gitignored, so a fresh clone has no addresses
until `./setup.sh` runs.

The client bootstrap probes the configured mirrors in order.  A client that
loaded the remote tree keeps the remote settings even if a LAN mirror answers
later; this avoids mixing a LAN SMB host with a remote HTTP session.

## Updater flow

```
resolve_app(app)
  -> static / github / vendor API / winget manifest
  -> Resolution(url, version, sha256, type, args)

download_to_staging()
  -> STC_STAGING_ROOT/<category>/<file>.part

verify()
  -> SHA-256 (if known)
  -> Authenticode via stc-osslsigncode (unless the catalog says unsigned)

promote_file()
  -> backup existing file under STC_BACKUP_ROOT
  -> atomic move into STC_APPS_ROOT
  -> update manifest.json
  -> update updater-status.json in both trees
```

Mutating commands take an exclusive lock (`appstore.lock`).  `check` and
`update` without `--apply` are read-only.

## Catalog

`html/applications.json` and `stcwinutils-remote/applications.json` are
byte-identical and machine-maintained.  Each app has:

```json
{
  "Name": "7-Zip",
  "File": "7zip.exe",
  "Type": "exe",
  "Url": "https://...",
  "Latest": {"Kind": "github", "Repo": "...", "Asset": "..."},
  "WingetId": "7zip.7zip",
  "Verify": {"Signature": "required", "Publisher": "Igor Pavlov"},
  "Cache": true,
  "Category": "Utilities"
}
```

`Cache` is the only field a profile changes (plus a `Latest` block for
catalog-only entries in full-offline mode).  `Source` distinguishes hand-tuned
entries (`local`) from generated winget entries.

## Generated and runtime files

Ignored by git:

- `.env`
- `html/settings.json`, `html/win`
- `stcwinutils-remote/settings.json`, `stcwinutils-remote/win`
- `manifest.json`, `appstore.lock`
- `html/updater-status.json`, `stcwinutils-remote/updater-status.json`
- `logs/`, `.cache/`, `backups/`, `data/`
- Office cache/build/state/ISO output

`manifest.json` can be rebuilt with `appstore.py baseline`; the updater status
files are rewritten on every mutating run.

## Extending the catalog

1. Add the entry to `html/applications.json`.
2. Copy the same file to `stcwinutils-remote/applications.json` (or run the
   documented sync step).
3. Keep `Category` consistent with the containing object.
4. Add `Cache: true` only if you intend to mirror it; otherwise the client
   installs through winget.
5. Run `verify.py --changed` or `verify.py --offline --all --level 1`.

## Security boundaries

- The web roots are static file servers.  There is no application-level auth.
- SMB credentials are entered on the Windows client and stored by Windows, not
  by this repository.
- `.env` can contain internal addresses and account names; it is ignored and
  scanned by the leak checker.
- Installer signature verification is a supply-chain check, not a sandbox.
