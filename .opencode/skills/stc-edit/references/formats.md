# Edit formats

## Encoding table (pinned by `verify.py`)

| File | BOM | EOL |
|---|---|---|
| `stcwinutils.ps1` (both trees) | **yes** | LF |
| `settings.json`, `tweaks.json`, `tweak-presets.json` | **yes** | LF |
| `applications.json`, `packages.json`, `default.conf`, `inputXML.xaml` | no | LF |
| `launcher.ps1`, `win`, `modules/*.ps1` | no | LF |
| `updater-status.json` | no | LF (generated) |

Consequence: after `edit`, confirm the first three bytes did not change and no
CRLF appeared. `verify.py` fails `encoding` otherwise.

## Anchors

- **Python**: anchor on the `def` line plus the first body line. Functions are
  separated by `# ---` banners; `cmd_*` blocks are large, so include the
  `def cmd_x(args)` signature to disambiguate.
- **PowerShell monolith**: anchor on the `function Name {` line plus a unique
  line from its body. Two functions may share a body line (`$ErrorActionPreference`
  appears in several files), so never use that alone.
- **JSON catalog**: anchor on `"Name": "<app>"` and edit only that object. Keep
  field order as-is; add new fields at the end of the object. Do not re-sort.
- **XAML**: anchor on the element name plus one attribute; keep indentation.

## Two-tree rule

| Class | Files | Allowed divergence |
|---|---|---|
| identical | `applications.json`, `default.conf`, `tweaks.json`, `tweak-presets.json`, `packages.json`, `inputXML.xaml`, `StcAppItem.dll`, `modules/install-common.ps1`, `modules/tweaks-engine.ps1` | none |
| endpoint-only | `settings.json`, `stcwinutils.ps1`, `win`, `launcher.ps1`, `modules/{installers,menu,tweaks}.ps1` | URLs, IPs, ports, comments |

Apply the same code change to both files for the endpoint-only class; only the
endpoint values differ. `verify.py` compares them as a multiset of code lines
with endpoints masked, so a missing mirror is caught.

## Style

- JSON: 2 spaces, `Name`/`File`/`Type` first, booleans unquoted, no trailing
  commas, final newline.
- Python: `from __future__ import annotations`, type hints, `Path`, dataclasses
  for records, `log.info("[TAG] %s", key)` style, no prints.
- PowerShell: 4 spaces, `Verb-Noun` functions, `param()` block first, backtick
  only when needed, `[string]` casts at boundaries.

## Post-edit checklist

1. `git diff --stat` — only intended files.
2. `verify.py --changed` — green.
3. Both trees updated (shared change).
4. No BOM/CRLF drift.
5. Behavior change → test added (`tests/`) or Windows checklist noted.
