# PowerShell templates

## Section banner

Match the file's existing width and style:

```powershell
# ---------------------------------------------------------------------------
# Short imperative title
# ---------------------------------------------------------------------------
```

## Function skeleton

```powershell
function Get-StcThing {
    param(
        [Parameter(Mandatory)] [string]$Name,
        [string]$Log = ''
    )

    try {
        $result = Invoke-Something -Name $Name
        Write-Log "Loaded $Name" 'INFO'
        return $result
    } catch {
        Write-StcError 'Get-StcThing' $_
        throw
    }
}
```

Rules: `param()` first, `[Parameter(Mandatory)]` for required input, verbose
helpers are `Verb-StcNoun`, every catch either rethrows or returns a documented
empty value. No `Write-Host` in functions that run under a job.

## Settings + endpoints

```powershell
$settingsPath = Join-Path $script:ScriptDir 'settings.json'
$settings = @{}
if (Test-Path -LiteralPath $settingsPath) {
    try { $settings = Get-Content -LiteralPath $settingsPath -Raw | ConvertFrom-Json }
    catch { Write-Warning "Could not read settings.json: $_" }
}
$base = [string]$settings.BaseUrl
$fallbackBase = [string]$settings.FallbackBaseUrl
if ($env:STC_BASE_URL) { $base = [string]$env:STC_BASE_URL }
if ($env:STC_FALLBACK_BASE_URL) { $fallbackBase = [string]$env:STC_FALLBACK_BASE_URL }
if (-not $base) { $base = 'http://<lan-ip>/stc' }          # LAN tree literal
if (-not $fallbackBase) { $fallbackBase = 'http://<lan-ip>:8088' }
```

The remote tree uses `<remote-ip>` in both literals and in `settings.json`.
Only those values differ.

## Download with fallback (module context)

```powershell
$relative = "Apps/$($app.File)"
try {
    Invoke-StcDownload -Uri "$base/tools/$relative" -OutFile $target -Progress $onBytes
} catch {
    Write-Log "Primary mirror failed for $($app.Name): $($_.Exception.Message)" 'WARN'
    Invoke-StcDownload -Uri "$fallbackBase/tools/$relative" -OutFile $target -Progress $onBytes
}
```

`Invoke-StcDownload` streams with real progress and a 300 s default timeout;
do not replace it with a bare `Invoke-WebRequest` in UI paths.

## Install dispatch

```powershell
Invoke-AppInstaller -App $app -InstallerPath $target -Log {
    param($message, $level)
    Write-Log $message $level
}
```

`Invoke-AppInstaller` dispatches on `Type` (`winget`, `msi`, `msix`, `zip`,
`iso`, `exe`) and already checks `Get-AppInstallState`/`Test-AppConflict`.

## Mirroring

1. Change `html/<file>`.
2. Apply the identical change to `stcwinutils-remote/<file>`, leaving endpoints
   untouched.
3. `verify.py --changed` → `catalog-sync` must pass.

Never `cp html/x stcwinutils-remote/x` for endpoint-only files.
