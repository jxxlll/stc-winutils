# Installer cache profiles

The catalog stores one flag per app: `Cache: true` means the updater keeps a
local installer, `Cache: false` means the Windows client installs it through
winget.  A profile rewrites those flags in both `applications.json` trees.

Apply a profile without downloading anything:

```bash
python3 appstore.py profile --set curated --apply
```

Preview only (no writes):

```bash
python3 appstore.py profile --set full-offline
```

## `curated` (default)

- Caches every hand-tuned app (`Source: local`).
- Caches the winget IDs listed in `catalog/curated.json`.
- Leaves the rest of the winget catalog available for client-side install.
- Typical size: about 63 local installers, dominated by browsers, tools, and
  the hand-tuned packages.

This is the right choice for a first deployment and for hosts with limited
disk.  Restore it after experimenting with another profile.

## `winget`

- Sets `Cache: false` on every app.
- The server still provides the catalog and tool assets, but no installers.
- The Windows client downloads each app from winget at install time.
- Use this on a very small host, or when all clients have reliable internet
  and you do not want to maintain a depot.

The SMB quick-mount buttons and the tools/stress folders still work; only the
installer depot is empty.

## `full-offline`

- Adds `Latest: {Kind: winget, Id: ...}` to catalog-only entries that have a
  winget ID.
- Marks every app with a mirrorable installer as `Cache: true`.
- Skips `msstore:` package IDs and entries with no resolvable installer.
- Optional download and reconciliation:

```bash
python3 appstore.py profile --set full-offline --apply --download --reconcile
```

`--download` resolves each app, downloads to staging, verifies the signature,
and promotes it.  `--reconcile` then sets `Cache: true` only for files that
actually exist with a plausible size.  Apps that fail stay `Cache: false`, so
clients fall back to winget instead of requesting a missing file.

Full offline mode can be hundreds of gigabytes.  Check `STC_APPS_ROOT` first:

```bash
df -h "$STC_APPS_ROOT"
```

## Switching profiles

Profiles are reversible because the catalog records the decision, not a hidden
state file:

```bash
# back to the small depot
python3 appstore.py profile --set curated --apply
```

Files downloaded for a previous profile are not deleted automatically.  Remove
them deliberately after checking the catalog, or keep them for a later offline
window.

## How resolution works

- Hand-tuned entries keep their `Latest.Kind` (static, github, vendor API, ...).
- Catalog-only entries have only `WingetId`; the profile adds a winget
  `Latest` block so `resolve_app()` can fetch the installer manifest.
- `winget_resolver.py` reads `microsoft/winget-pkgs`, picks the x64 installer,
  and returns URL, SHA-256, type, and silent switches.
- `msstore:` IDs cannot be mirrored; they remain client-side winget installs.

## Verification

```bash
python3 appstore.py profile --set full-offline
python3 appstore.py check --json
python3 appstore.py verify --hashes
```

`check` compares the depot with upstream; `verify` runs the local signature and
hash checks.  The updater's normal `--apply` path performs the same checks
before promotion.
