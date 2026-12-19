$ErrorActionPreference = "Stop"

$base = [string]$env:STC_BASE_URL
$fallbackBase = [string]$env:STC_FALLBACK_BASE_URL
if (-not $base -or -not $fallbackBase) {
    $settingsCandidates = @()
    if ($PSScriptRoot) { $settingsCandidates += (Join-Path (Split-Path -Parent $PSScriptRoot) 'settings.json') }
    $settingsCandidates += (Join-Path $env:TEMP 'stcwinutils\settings.json')
    foreach ($candidate in $settingsCandidates) {
        if (Test-Path -LiteralPath $candidate) {
            try {
                $settings = Get-Content -LiteralPath $candidate -Raw | ConvertFrom-Json
                if (-not $base) { $base = [string]$settings.BaseUrl }
                if (-not $fallbackBase) { $fallbackBase = [string]$settings.FallbackBaseUrl }
                break
            } catch { }
        }
    }
}
if (-not $base) {
    Write-Host "[ERROR] Deployment settings are missing. Run ./setup.sh on the server." -ForegroundColor Red
    return
}
if (-not $fallbackBase) { $fallbackBase = $base }
$env:STC_BASE_URL = $base
$env:STC_FALLBACK_BASE_URL = $fallbackBase

# Prefer the portless gateway URL, with the direct nginx port as fallback.
try {
    [void](Invoke-WebRequest -Uri "$base/settings.json" -UseBasicParsing -TimeoutSec 5 -ErrorAction Stop)
} catch {
    if ($fallbackBase -and $fallbackBase -ne $base) {
        Write-Host "[WARN] $base is unreachable; using $fallbackBase." -ForegroundColor Yellow
        $base = $fallbackBase
        $env:STC_BASE_URL = $base
    }
}

Write-Host "========================================" -ForegroundColor Cyan
Write-Host "     WINDOWS TWEAKS & CLEANUP           " -ForegroundColor Cyan
Write-Host "========================================" -ForegroundColor Cyan

# Load the shared engine. It is local when this file is run from the repo, and
# fetched over HTTP when the menu pipes the script straight into iex.
$engineLocal = $null
if ($PSScriptRoot) {
    $engineLocal = Join-Path $PSScriptRoot "tweaks-engine.ps1"
}

if ($engineLocal -and (Test-Path -LiteralPath $engineLocal)) {
    . $engineLocal
} else {
    $engineTemp = Join-Path $env:TEMP "stc-tweaks-engine.ps1"
    Invoke-WebRequest -Uri "$base/modules/tweaks-engine.ps1" -OutFile $engineTemp -UseBasicParsing -ErrorAction Stop
    . $engineTemp
}

$jsonLocal = $null
if ($PSScriptRoot) {
    $jsonLocal = Join-Path (Split-Path -Parent $PSScriptRoot) "tweaks.json"
}

if ($jsonLocal -and (Test-Path -LiteralPath $jsonLocal)) {
    $tweaks = Get-Content -LiteralPath $jsonLocal -Raw | ConvertFrom-Json
} else {
    $tweaks = (Invoke-WebRequest -Uri "$base/tweaks.json" -UseBasicParsing).Content | ConvertFrom-Json
}

if (-not (Test-TweakAdmin)) {
    Write-Host "[WARN] Not running as administrator. Tweaks marked [admin] will fail." -ForegroundColor Yellow
}

$logAction = {
    param($Message, $Level)
    $color = switch ($Level) {
        'ERROR'   { 'Red' }
        'WARN'    { 'Yellow' }
        'SUCCESS' { 'Green' }
        default   { 'Gray' }
    }
    Write-Host "[$Level] $Message" -ForegroundColor $color
}

$backupIds = @(Get-TweakIdsWithBackup)
if ($backupIds.Count -gt 0) {
    Write-Host "[INFO] $($backupIds.Count) tweak backup(s) available for undo." -ForegroundColor DarkGray
}

$map = @{}
$index = 0
foreach ($group in ($tweaks | Group-Object Category)) {
    Write-Host "`n--- $($group.Name) ---" -ForegroundColor Yellow
    foreach ($tweak in $group.Group) {
        $index++
        $map[$index] = $tweak
        $admin = if ($tweak.RequiresAdmin -eq $true) { " [admin]" } else { "" }
        Write-Host ("  [{0}] {1}{2}" -f $index, $tweak.Name, $admin)
    }
}

Write-Host "`nEnter numbers (for example 1,3,5), 'safe' for all non-admin tweaks, or 'all'."
Write-Host "Enter 'undo' to revert every tweak that has a saved backup." -ForegroundColor DarkGray
$selection = (Read-Host "Selection").Trim()

if ($selection -match '^(u|undo)$') {
    $undoable = @($tweaks | Where-Object { $backupIds -contains [string]$_.Id -or $_.UndoScript })
    if ($undoable.Count -eq 0) {
        Write-Host "No saved tweak backups were found." -ForegroundColor Yellow
        Read-Host "Press Enter to return to menu..."
        iwr -useb "$base/modules/menu.ps1" | iex
        return
    }
    Write-Host "`nThe following tweaks will be reverted:" -ForegroundColor Cyan
    foreach ($tweak in $undoable) { Write-Host "  - $($tweak.Name)" }
    if ((Read-Host "`nRevert these tweaks? (y/N)") -notmatch '^(y|yes)$') {
        Write-Host "Cancelled." -ForegroundColor Yellow
        Read-Host "Press Enter to return to menu..."
        iwr -useb "$base/modules/menu.ps1" | iex
        return
    }

    $reverted = 0
    $failed = 0
    foreach ($tweak in $undoable) {
        & $logAction "Reverting $($tweak.Name)..." 'TWEAK'
        $result = Invoke-TweakUndo -Tweak $tweak -Log $logAction
        if ($result.Success) {
            $reverted++
            & $logAction "Reverted: $($result.Name)" 'SUCCESS'
        } else {
            $failed++
            & $logAction "Could not revert $($result.Name): $($result.Message)" 'ERROR'
        }
    }
    & $logAction "Undo completed: $reverted reverted, $failed failed." 'SUCCESS'
    Read-Host "Press Enter to return to menu..."
    iwr -useb "$base/modules/menu.ps1" | iex
    return
}

$selected = New-Object System.Collections.ArrayList
switch ($selection.ToLower()) {
    'all' {
        foreach ($tweak in $tweaks) { [void]$selected.Add($tweak) }
    }
    'safe' {
        foreach ($tweak in $tweaks) {
            if ($tweak.RequiresAdmin -ne $true -and $tweak.Category -ne 'Advanced') {
                [void]$selected.Add($tweak)
            }
        }
    }
    default {
        foreach ($part in ($selection -split '[, ]+')) {
            if ($part -match '^\d+$' -and $map.ContainsKey([int]$part)) {
                [void]$selected.Add($map[[int]$part])
            }
        }
    }
}

if ($selected.Count -eq 0) {
    Write-Host "`nNo tweaks selected." -ForegroundColor Yellow
    Read-Host "Press Enter to return to menu..."
    iwr -useb "$base/modules/menu.ps1" | iex
    return
}

Write-Host "`nThe following $($selected.Count) tweaks will be applied:" -ForegroundColor Cyan
foreach ($tweak in $selected) { Write-Host "  - $($tweak.Name)" }

if ((Read-Host "`nApply these tweaks? (y/N)") -notmatch '^(y|yes)$') {
    Write-Host "Cancelled." -ForegroundColor Yellow
    Read-Host "Press Enter to return to menu..."
    iwr -useb "$base/modules/menu.ps1" | iex
    return
}

if ((Read-Host "Create a restore point first? (y/N)") -match '^(y|yes)$') {
    try {
        & $logAction "Creating a System Restore point (this can take a minute)..." 'INFO'
        New-TweakRestorePoint -Description "STC WinUtil - before tweaks $(Get-Date -Format 'yyyy-MM-dd HH:mm')"
        & $logAction "System Restore point created." 'SUCCESS'
    } catch {
        & $logAction "Restore point failed: $_" 'ERROR'
        if ((Read-Host "Continue without a restore point? (y/N)") -notmatch '^(y|yes)$') {
            Write-Host "Cancelled." -ForegroundColor Yellow
            Read-Host "Press Enter to return to menu..."
            iwr -useb "$base/modules/menu.ps1" | iex
            return
        }
    }
}

$summary = Invoke-TweakBatch -Tweaks $selected.ToArray() -Log $logAction
if ($summary.Failed -gt 0) {
    Write-Host "`nTweaks applied with errors. Review the log above." -ForegroundColor Yellow
} else {
    Write-Host "`nWindows tweaks applied. Reboot for all changes to take effect." -ForegroundColor Green
}

Read-Host "Press Enter to return to menu..."
iwr -useb "$base/modules/menu.ps1" | iex
