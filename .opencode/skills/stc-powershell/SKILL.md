---
name: STC PowerShell Client
description: >-
  Use for stcwinutils.ps1, launcher.ps1, win, and html/modules/*.ps1 (menu,
  installers, install-common, tweaks, tweaks-engine), WPF UI behavior, app
  install flow, SMB quick-mount, and client-side launch/bootstrap. Covers PS 5.1
  limits, BOM/encoding, endpoint resolution, and what can be tested off-Windows.
---

# PowerShell client

## Layout

| File | Role |
|---|---|
| `html/stcwinutils.ps1` | WPF app: app list, install jobs, tweaks, SMB mount, logging (`2.4k` lines) |
| `html/launcher.ps1` | bootstrap: resolve base URL → fetch/launch main script |
| `html/win` | extensionless entrypoint served by the gateway (`irm .../win \| iex`) |
| `html/modules/menu.ps1` | text menu fallback |
| `html/modules/installers.ps1` | package-driven installer flow |
| `html/modules/install-common.ps1` | download/verify/install helpers (winget, msi, msix, zip, iso) |
| `html/modules/tweaks.ps1`, `tweaks-engine.ps1` | tweak selection and apply engine |

`html/` is the LAN tree; `stcwinutils-remote/` is the Tailscale tree. Endpoints
differ by design — never copy one over the other.

## Constraints

- **Windows PowerShell 5.1**: no `??`, `?.`, ternary `? :`, `-Parallel`,
  `Get-Content -AsByteStream`. Assume .NET Framework 4.x and WPF/STA.
- `stcwinutils.ps1` keeps its UTF-8 **BOM**; modules, `win`, `launcher.ps1` must
  stay **BOM-free**. LF endings.
- Endpoint resolution order: `$env:STC_BASE_URL` → `settings.json` →
  per-script hardcoded fallback. Preserve all three; add no fourth mechanism.
- Log through `Write-Log` / `Write-StcTrace`; do not introduce `Write-Host` in
  code paths that run under cron or jobs.
- User-facing text is plain ASCII (console code pages); no emoji.
- Prefer a module-local change over editing the monolith. If a helper is shared,
  put it in `install-common.ps1` and mirror to both trees.

## Testing here

```bash
python3 .opencode/skills/stc-verify/scripts/verify.py --paths html/modules/menu.ps1
```

That parses via the `mcr.microsoft.com/powershell:lts-alpine` container (AST only,
no network). WPF/UI behavior cannot run on this host: verify statically, then use
the Windows client checklist in `references/client.md` (launch, app list, one
install, one tweak, SMB mount, log file).

## Templates

`references/templates.md` — section header, function skeleton, logging, settings
load, URL fetch with fallback. `references/client.md` — structure, SMB flow,
trace mode, Windows smoke checklist, common regressions.
