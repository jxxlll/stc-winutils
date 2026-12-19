# appstore.py internals

## Constants

`BASE_DIR=<repo-root>`; `APPS_ROOT=<apps-root>`;
`STAGING_ROOT=…/<staging-root>`; `BACKUP_ROOT=…/<backup-root>/apps`;
`CATALOG_PATHS`/`STATUS_PATHS` are both web roots; `LOCK_PATH=appstore.lock`;
`CACHE_DIR=.cache`; `LOG_DIR=logs`. `APPSTORE_VERSION` is stamped into status.

The script is stdlib-only and does not rewrite PowerShell or the UI.

## Status document (`updater-status.json`, schema 1)

```json
{
  "schema": 1, "appstore_version": "1.0.0", "host": "Teknisi",
  "command": "update", "ok": false, "error": null,
  "started_at": "...Z", "finished_at": "...Z", "duration_seconds": 402.9,
  "signature_image": "stc-osslsigncode:latest",
  "summary": {"total": 242, "updated": 4, "current": 49, "manual": 5,
              "would_update": 0, "missing": 0, "modified": 0,
              "winget": 174, "failed": 10},
  "apps": [{"file": "Browsers/Brave.exe", "name": "...", "status": "current"}]
}
```

`ok` is the updater's verdict, not repo health. Individual `status` values:
`current`, `update`, `missing`, `modified`, `manual`, `winget`, `failed`.

## Flow

1. `load_catalog()` reads `html/applications.json` (master).
2. `select_apps()` applies `--only`/`--app` (matches key, File, Name, or stem).
3. `resolve_app()` dispatches on `Latest.Kind`: `static`, `winget`, `github`,
   `edge`, `node-lts`, `python`, `7zip`, `winrar`, `vlc`, `slack`,
   `libreoffice`, `hwinfo`. `static` uses `Latest.VersionRegex` against `Url`.
4. `evaluate()` compares resolution + manifest (hash/size/version).
5. `audit_live()` verifies the live file with Docker (`stc-osslsigncode:latest`)
   and `publisher_matches()` on the certificate subject (O or CN).
6. `download_to_staging()` → `verify_file()` (hash, magic, signature) →
   `promote_file()` (atomic move, backup, prune) → manifest update.
7. `write_status()` writes both web roots atomically.

## Cache and network

`fetch_json`/`fetch_text` cache by URL hash under `.cache/` with a TTL
(default 3600 s); `--refresh` bypasses it. Upstreams: GitHub API, nodejs.org,
python.org, vendor download pages, winget resolution data. A full refresh is
minutes; never part of verification.

## Concurrency and safety

- `exclusive_lock()` holds `appstore.lock` with `fcntl` for the whole run.
- Writes use `atomic_write_json`/`atomic_write_text` (temp file, fsync, replace).
- Promotion backs up the old file before replacing it; `rollback` restores a
  backup by name and updates the manifest.
- Logging is `RotatingFileHandler`-based (`appstore.log`), so stdout must stay
  clean; machine output is `--json` via `emit_json`.

## Hazards when editing

- Signatures: `verify` may be unavailable in this container; treat `failed` with
  `signature_error` as environmental before assuming a bad download.
- `evaluate()` treats a changed upstream size/hash as `modified`; do not "fix" it
  by editing `manifest.json`.
- `applications.json` is written by the updater after a successful promotion, so
  a concurrent hand-edit can be lost. Edit while no update runs.
- `is_mirrored()` keeps `Type=="winget"` entries catalog-only; they have no `Url`
  and must not gain a fake one.

## Testing

`tests/test_appstore.py` covers the pure helpers without network or disk writes.
For a resolver change, add a fixture-based test around `version_from_url` or the
regex, not a live HTTP call.
