---
name: STC Python / Depot
description: >-
  Use for appstore.py, winget_resolver.py, tools/*.py, catalog entries,
  applications.json, manifest.json, installer URLs, version resolvers, and
  Authenticode/signature behavior. Carries the depot flow, state files, offline
  test rules, and code templates so changes do not require reading 2.3k lines.
---

# Python and the installer depot

## Map

```bash
grep -n "def cmd_\|def resolve_app\|def evaluate\|def install_app" appstore.py
grep -n "" .cache/ai/index.txt | grep appstore | head -40
```

Flow: `select_apps` → `resolve_app` (per-kind resolver or winget) → `evaluate`
against `manifest.json` → optional `audit_live` (signature via Docker) →
`download_to_staging` → `verify_file` → `promote_file` → `write_status`.
`appstore.py` is the **only** writer of `applications.json`, `manifest.json`, and
`updater-status.json`.

## Commands

```bash
python3 appstore.py status --json | jq -c '.summary'
python3 appstore.py check --app Brave --json          # network
python3 appstore.py update --dry-run --app Brave --json
python3 appstore.py update --apply --app Brave        # mutates depot: ask first
python3 appstore.py rollback --app Brave --list
```

Flags: `--only CATEGORY`, `--app NAME|FILE`, `--refresh`, `--json`, `--apply`,
`--dry-run`, `--force`, `--include-manual`. Full runs take ~7 minutes and touch
`<data-root>`; never use them as a test.

## Rules

- Standard library only (`urllib`, `argparse`, `json`, `hashlib`). No new deps.
- All JSON writes go through `atomic_write_json` / `atomic_write_text`.
- Progress and failures go through `log` (`logging`), never `print`, so cron logs
  stay parseable.
- `applications.json` is hand-extensible: keep required fields, keep the entry
  under the right category key, and update both trees.
- `manifest.json` is generated state: regenerate with `baseline`, do not hand-edit.
- Concurrency: `appstore.py` takes `appstore.lock`; do not run two instances.
- Network is cached under `.cache/`; `--refresh` bypasses TTL. Offline edits must
  not require network to verify.

## Test

```bash
PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s tests -t . -q
```

`tests/test_appstore.py` covers pure helpers (versions, publisher DN, magic bytes,
selection). Add a case there for any new pure function; keep it network-free.

## Templates

`references/templates.md` — catalog entry, new subcommand, new resolver, status
record, atomic write. `references/appstore.md` — flow, state files, hazards.
