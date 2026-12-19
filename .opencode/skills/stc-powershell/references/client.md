# PowerShell client reference

## Structure of `stcwinutils.ps1`

| Region | What lives there |
|---|---|
| startup (1–175) | trace, assemblies, proxy off, script dir, `settings.json` load, env overrides |
| logging (177–~400) | `$script:LogQueue`, `Write-Log`, `Write-StcError`, console buffer |
| model/UI (~400–1010) | `StcAppItem` (DLL or inline C# fallback), app list, filters, details, presets |
| install engine (1015–1368) | `Start-InstallJob` in a separate runspace; UI never blocks |
| SMB/mount (1369–end) | `Test-StcAdmin`, `Resolve-StcSmbHost`, `Connect-StcShare`, dialogs |
| launch | `inputXML.xaml` (line ~105) → `XamlReader` → window |

Modules are fetched separately and dot-run by the launcher/UI; `install-common.ps1`
holds `Invoke-StcDownload`, `ConvertTo-StcVersion`, `Get-AppInstallState`,
`Test-AppConflict`, `Resolve-StcWinget`, `Invoke-AppInstaller`.

## Boot sequence

1. `win` sets `$env:STC_BASE_URL` and fetches `launcher.ps1`.
2. `launcher.ps1` resolves base/fallback (env → `settings.json` → literal),
   probes reachable mirrors, fetches `stcwinutils.ps1`.
3. `stcwinutils.ps1` loads `settings.json`, applies env overrides, loads XAML,
   loads `StcAppItem.dll` (falls back to inline C#), then populates the app list
   from `applications.json`.
4. Installs run in a background runspace; UI updates are marshalled back.

## Endpoints

`STC_BASE_URL` / `STC_FALLBACK_BASE_URL` env vars win; then `settings.json`
(`BaseUrl`, `FallbackBaseUrl`); then a literal per-script fallback. LAN tree uses
`<lan-ip>`, Tailscale tree uses `<remote-ip>`. Never introduce a fourth
resolution mechanism; never copy one tree's literals into the other.

## SMB quick mount

`Resolve-StcSmbHost` probes LAN host, Tailscale host, and `<lan-host>`, with a
fast TCP check before `net use`. Guest logons are blocked on Win11 24H2+ (needs
signing), so authenticated `users` credentials are preferred and saved via
`cmdkey`. Failure codes are mapped by `Format-NetUseError`; do not treat ambiguous
`net use` output as success.

## Debugging

- `STC_TRACE=1` → `%TEMP%\stcwinutils\trace.log` (stage + ms), `Write-StcTrace`.
- `Write-StcError` records exception type, message, script stack, and PS edition.
- Log file: `Join-Path $env:TEMP 'stcwinutils\...'`; the UI log pane drains
  `$script:LogQueue` on a dispatcher timer.

## Off-Windows verification

```bash
python3 .opencode/skills/stc-verify/scripts/verify.py --paths <changed.ps1>
```

Parse-only. Then, on a Windows client:

1. `irm http://<host>/win | iex` opens the window (no console errors).
2. App list renders; filters/presets work; app count matches catalog.
3. Install one small app end-to-end; log shows download → verify → install.
4. Apply one reversible tweak.
5. Mount a share with the `users` account; reconnect after reboot.
6. `Get-Content $env:TEMP\stcwinutils\trace.log -Tail 20` has no `ERR`.

## Common regressions

- BOM lost from `stcwinutils.ps1` → mangled non-ASCII and diff noise.
- PS7 syntax (`??`, `?.`, ternary) → parse failure on Windows PowerShell 5.1.
- Base URL edit applied to one tree only → `catalog-sync` drift / wrong mirror.
- New `Write-Host` in a worker → log lost from the UI pane.
- `$PSScriptRoot` assumption broken when dot-sourced (modules define their own).
