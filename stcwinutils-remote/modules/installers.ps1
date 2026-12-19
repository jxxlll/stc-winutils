$ErrorActionPreference = "Stop"
$ProgressPreference = "Continue"

$base = [string]$env:STC_BASE_URL
$fallbackBase = [string]$env:STC_FALLBACK_BASE_URL
if (-not $base) {
    $settingsCandidates = @()
    if ($PSScriptRoot) {
        $settingsCandidates += (Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'settings.json')
        $settingsCandidates += (Join-Path (Split-Path -Parent $PSScriptRoot) 'settings.json')
    }
    $settingsCandidates += (Join-Path $env:TEMP 'stcwinutils\settings.json')
    foreach ($candidate in $settingsCandidates) {
        if (Test-Path -LiteralPath $candidate) {
            try {
                $settings = Get-Content -LiteralPath $candidate -Raw | ConvertFrom-Json
                $base = [string]$settings.BaseUrl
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

$appsBase = "$base/tools/Apps"
$fallbackAppsBase = "$fallbackBase/tools/Apps"
$pkg = [string]$env:STC_PKG

function Test-Admin {
    try {
        $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
        $principal = New-Object Security.Principal.WindowsPrincipal($identity)
        return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch {
        return $false
    }
}

# Silent installers fail without elevation. Re-launch elevated and exit.
if (-not (Test-Admin)) {
    Write-Host "[INFO] Requesting administrator rights..." -ForegroundColor Yellow
    $command = "`$env:STC_BASE_URL='$base'; `$env:STC_FALLBACK_BASE_URL='$fallbackBase'; `$env:STC_PKG='$pkg'; iwr -useb '$base/modules/installers.ps1' | iex"
    Start-Process -FilePath "powershell.exe" -Verb RunAs -ArgumentList @(
        "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", $command
    )
    return
}

function Get-StcJson {
    param(
        [Parameter(Mandatory)] [string]$Url,
        [Parameter(Mandatory)] [string]$CacheName,
        [int]$MaxAgeMinutes = 360
    )

    $cacheDir = Join-Path $env:LOCALAPPDATA 'STCWinUtil\cache'
    $cacheFile = Join-Path $cacheDir $CacheName
    if (Test-Path -LiteralPath $cacheFile) {
        $age = (Get-Date) - (Get-Item -LiteralPath $cacheFile).LastWriteTime
        if ($age.TotalMinutes -lt $MaxAgeMinutes) {
            try { return (Get-Content -LiteralPath $cacheFile -Raw | ConvertFrom-Json) } catch { }
        }
    }

    try {
        $data = Invoke-RestMethod -Uri $Url -UseBasicParsing -ErrorAction Stop
        New-Item -ItemType Directory -Path $cacheDir -Force | Out-Null
        $data | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $cacheFile -Encoding UTF8
        return $data
    } catch {
        if (Test-Path -LiteralPath $cacheFile) {
            Write-Host "[WARN] Using cached $CacheName (server unavailable)." -ForegroundColor Yellow
            return (Get-Content -LiteralPath $cacheFile -Raw | ConvertFrom-Json)
        }
        throw
    }
}

Write-Host "========================================" -ForegroundColor Cyan
Write-Host "     STC WINUTIL - APP INSTALLER        " -ForegroundColor Cyan
if ($pkg -and $pkg -ne 'custom') {
    Write-Host "     Package: $pkg" -ForegroundColor Cyan
}
Write-Host "========================================" -ForegroundColor Cyan

# Shared install/verify helpers.
$commonLocal = $null
if ($PSScriptRoot) { $commonLocal = Join-Path $PSScriptRoot "install-common.ps1" }
if ($commonLocal -and (Test-Path -LiteralPath $commonLocal)) {
    . $commonLocal
} else {
    $commonTemp = Join-Path $env:TEMP "stc-install-common.ps1"
    Invoke-WebRequest -Uri "$base/modules/install-common.ps1" -OutFile $commonTemp -UseBasicParsing -ErrorAction Stop
    . $commonTemp
}

Write-Host "[INFO] Loading application catalog..." -ForegroundColor Cyan
try {
    $catalog = Get-StcJson -Url "$base/applications.json" -CacheName "applications.json" -MaxAgeMinutes 0
} catch {
    Write-Host "[ERROR] Could not load applications.json: $_" -ForegroundColor Red
    Read-Host "Press Enter to return to menu..."
    return
}

$index = @{}
foreach ($cat in $catalog.PSObject.Properties.Name) {
    foreach ($app in $catalog.$cat) {
        $index[[string]$app.Name] = @{ Category = $cat; App = $app }
    }
}

$selected = New-Object System.Collections.ArrayList

function Expand-StcSelection {
    param([string]$Text, [int]$Max)

    $picked = New-Object System.Collections.Generic.SortedSet[int]
    foreach ($part in ($Text -split ',')) {
        $piece = $part.Trim()
        if (-not $piece) { continue }
        if ($piece -match '^(\d+)\s*-\s*(\d+)$') {
            $from = [int]$Matches[1]; $to = [int]$Matches[2]
            if ($from -gt $to) { $tmp = $from; $from = $to; $to = $tmp }
            for ($i = $from; $i -le $to; $i++) {
                if ($i -ge 1 -and $i -le $Max) { [void]$picked.Add($i) }
            }
        } elseif ($piece -match '^\d+$') {
            $i = [int]$piece
            if ($i -ge 1 -and $i -le $Max) { [void]$picked.Add($i) }
        }
    }
    return @($picked)
}

if ($pkg -and $pkg -ne 'custom') {
    try {
        $packages = Get-StcJson -Url "$base/packages.json" -CacheName "packages.json" -MaxAgeMinutes 0
    } catch {
        Write-Host "[ERROR] Could not load packages.json: $_" -ForegroundColor Red
        Read-Host "Press Enter to return to menu..."
        return
    }

    $names = @($packages.$pkg)
    if ($names.Count -eq 0) {
        Write-Host "[ERROR] Package '$pkg' is empty or unknown." -ForegroundColor Red
        Read-Host "Press Enter to return to menu..."
        return
    }

    foreach ($name in $names) {
        if ($index.ContainsKey([string]$name)) {
            [void]$selected.Add($index[[string]$name])
        } else {
            Write-Host "[WARN] Package entry '$name' is not in applications.json." -ForegroundColor Yellow
        }
    }

    Write-Host "`nPackage '$pkg' contains:" -ForegroundColor Cyan
    foreach ($entry in $selected) {
        $tag = 'WINGET'
        if ($entry.App.Cache) { $tag = 'LOCAL' }
        Write-Host ("  - {0} [{1}]" -f $entry.App.Name, $tag)
    }
    if ((Read-Host "`nInstall this package now? (y/N)") -notmatch '^(y|yes)$') {
        Write-Host "Cancelled." -ForegroundColor Yellow
        Read-Host "Press Enter to return to menu..."
        return
    }
} else {
    $categoryNames = @($catalog.PSObject.Properties.Name)
    Write-Host "`nCategories:" -ForegroundColor Cyan
    for ($i = 0; $i -lt $categoryNames.Count; $i++) {
        $name = $categoryNames[$i]
        Write-Host ("  [{0,3}] {1} ({2})" -f ($i + 1), $name, @($catalog.$name).Count)
    }

    $answer = Read-Host "`nCategory number, exact name, or A for all"
    if ($answer -match '^(q|quit|exit)$') { return }

    $chosenCategories = @()
    if ($answer -match '^(a|all)$') {
        $chosenCategories = $categoryNames
    } elseif ($answer -match '^\d+$' -and [int]$answer -ge 1 -and [int]$answer -le $categoryNames.Count) {
        $chosenCategories = @($categoryNames[[int]$answer - 1])
    } else {
        $match = $categoryNames | Where-Object { $_ -eq $answer }
        if (-not $match) {
            Write-Host "Unknown category '$answer'." -ForegroundColor Red
            Read-Host "Press Enter to return to menu..."
            return
        }
        $chosenCategories = @($match)
    }

    foreach ($cat in $chosenCategories) {
        $apps = @($catalog.$cat)
        Write-Host "`n--- $cat ---" -ForegroundColor Yellow
        for ($i = 0; $i -lt $apps.Count; $i++) {
            $tag = 'WINGET'
            if ($apps[$i].Cache) { $tag = 'LOCAL ' }
            Write-Host ("  [{0,3}] {1,-44} [{2}]" -f ($i + 1), $apps[$i].Name, $tag)
        }
        $picks = Read-Host "Select app numbers (comma separated, ranges ok, Enter to skip)"
        if (-not $picks) { continue }
        foreach ($n in (Expand-StcSelection -Text $picks -Max $apps.Count)) {
            [void]$selected.Add(@{ Category = $cat; App = $apps[$n - 1] })
        }
    }
}

if ($selected.Count -eq 0) {
    Write-Host "`nNo applications selected." -ForegroundColor Yellow
    Read-Host "Press Enter to return to menu..."
    iwr -useb "$base/modules/menu.ps1" | iex
    return
}

$logAction = {
    param($Message, $Level)
    $color = switch ($Level) {
        'ERROR' { 'Red' }
        'WARN'  { 'Yellow' }
        'SUCCESS' { 'Green' }
        'DOWNLOAD' { 'Cyan' }
        'WINGET' { 'DarkGray' }
        default { 'Gray' }
    }
    Write-Host "[$Level] $Message" -ForegroundColor $color
}

$installedCount = 0
$skipped = 0
$failed = 0
$wingetAvailable = [bool](Resolve-StcWinget)
if (-not $wingetAvailable) {
    Write-Host "[WARN] winget is not available; catalog-only apps will need manual installation." -ForegroundColor Yellow
}

foreach ($entry in $selected) {
    $app = $entry.App
    $ok = $false

    # Skip the download entirely when detection already proves the app is
    # present.  This matters for multi-gigabyte ISOs.
    if ($app.Cache -and $app.Detect) {
        try { $pre = Get-AppInstallState -App $app } catch { $pre = $null }
        if ($pre -and $pre.Installed) {
            $version = if ($pre.Version) { " $($pre.Version)" } else { '' }
            & $logAction "$($app.Name)$version is already installed; skipping." 'SUCCESS'
            $skipped++
            continue
        }
    }

    # Refuse to pull a multi-gigabyte ISO when a different product already
    # owns the installation (for example Office 2021).
    if ($app.Conflict) {
        try {
            $conflict = Test-AppConflict -App $app
            if ($conflict.Conflict) {
                & $logAction $conflict.Message 'ERROR'
                $failed++
                continue
            }
        } catch {
            & $logAction "Could not check for conflicting software before $($app.Name): $_" 'ERROR'
            $failed++
            continue
        }
    }

    # 1. Local NAS copy first, when the app is mirrored.
    if ($app.Cache) {
        $url = "$appsBase/$($entry.Category)/$($app.File)"
        $fallbackUrl = "$fallbackAppsBase/$($entry.Category)/$($app.File)"
        $dest = Join-Path $env:TEMP $app.File
        try {
            Write-Host "[DOWNLOAD] $($app.Name)..." -ForegroundColor Cyan
            if ($app.RefreshDownload -or -not (Test-Path -LiteralPath $dest) -or (Get-Item -LiteralPath $dest).Length -lt 1024) {
                $progressAction = {
                    param($Percent, $Received, $TotalBytes)
                    $mb = "{0:N1} / {1:N1} MB" -f ($Received / 1MB), ($TotalBytes / 1MB)
                    if ($Percent -ge 0) {
                        Write-Progress -Activity "Downloading $($app.Name)" -Status "$Percent% ($mb)" -PercentComplete $Percent
                    } else {
                        Write-Progress -Activity "Downloading $($app.Name)" -Status $mb
                    }
                }
                try {
                    Invoke-StcDownload -Uri $url -OutFile $dest -Progress $progressAction | Out-Null
                } catch {
                    if (-not $fallbackUrl) { throw }
                    Write-Host "[WARN] Primary mirror unavailable; retrying via $fallbackBase..." -ForegroundColor Yellow
                    Invoke-StcDownload -Uri $fallbackUrl -OutFile $dest -Progress $progressAction | Out-Null
                }
                Write-Progress -Activity "Downloading $($app.Name)" -Completed
            }
            if ((Get-Item -LiteralPath $dest).Length -lt 1024) {
                throw "Downloaded installer is empty or corrupt."
            }

            $result = Invoke-AppInstaller -App $app -InstallerPath $dest -Log $logAction
            if ($result.Skipped) { $skipped++ } else { $installedCount++ }
            $ok = $true
        } catch {
            Write-Host "[WARN] Local copy of $($app.Name) failed: $_" -ForegroundColor Yellow
        }
    }

    # 2. winget for catalog-only apps, or when the local copy failed.
    if (-not $ok -and $wingetAvailable -and $app.WingetId) {
        try {
            $result = Invoke-AppInstaller -App $app -Log $logAction -Winget
            if ($result.Skipped) { $skipped++ } else { $installedCount++ }
            $ok = $true
        } catch {
            Write-Host "[WARN] winget could not install $($app.Name): $_" -ForegroundColor Yellow
        }
    }

    # 3. Last resort: point at the vendor page.
    if (-not $ok) {
        $failed++
        if ($app.Homepage) {
            Write-Host "[ERROR] $($app.Name) was not installed. Vendor page: $($app.Homepage)" -ForegroundColor Red
        } else {
            Write-Host "[ERROR] $($app.Name) was not installed." -ForegroundColor Red
        }
    }
}

Write-Host "`nInstallation batch completed: $installedCount installed, $skipped already present, $failed failed." -ForegroundColor Green
Read-Host "Press Enter to return to menu..."
iwr -useb "$base/modules/menu.ps1" | iex
