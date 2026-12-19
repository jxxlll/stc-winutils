cls
Write-Host "========================================" -ForegroundColor Cyan
Write-Host "       STC REPAIR SHOP - MAIN MENU      " -ForegroundColor Cyan
Write-Host "========================================" -ForegroundColor Cyan
Write-Host "[0] Launch WPF UI"
Write-Host "[1] Minimal Apps Package"
Write-Host "[2] Medium Apps Package"
Write-Host "[3] Custom Multi-Select App Installer (CTT Style)"
Write-Host "[4] Snappy Driver Installer (SMB)"
Write-Host "[5] Windows Tweaks & Telemetry Cleanup"
Write-Host "[6] Hardware Stress Testing Tools"
Write-Host "[7] Mount Network Storage"
Write-Host "[Q] Quit"
Write-Host ""

$base = [string]$env:STC_BASE_URL
$fallbackBase = [string]$env:STC_FALLBACK_BASE_URL
$settings = $null
if ($PSScriptRoot) {
    $settingsPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'settings.json'
    if (Test-Path -LiteralPath $settingsPath) {
        try { $settings = Get-Content -LiteralPath $settingsPath -Raw | ConvertFrom-Json } catch { }
    }
}
if (-not $settings) {
    $settingsPath = Join-Path $env:TEMP 'stcwinutils\settings.json'
    if (Test-Path -LiteralPath $settingsPath) {
        try { $settings = Get-Content -LiteralPath $settingsPath -Raw | ConvertFrom-Json } catch { }
    }
}
if (-not $base -and $settings -and $settings.BaseUrl) { $base = [string]$settings.BaseUrl }
if (-not $fallbackBase -and $settings -and $settings.FallbackBaseUrl) { $fallbackBase = [string]$settings.FallbackBaseUrl }
if (-not $base) {
    Write-Host "[ERROR] Deployment settings are missing. Run ./setup.sh on the server." -ForegroundColor Red
    return
}
if (-not $fallbackBase) { $fallbackBase = $base }
$env:STC_BASE_URL = $base
$env:STC_FALLBACK_BASE_URL = $fallbackBase

# Prefer the portless gateway URL; drop to the direct nginx port when mDNS or
# the gateway route is unavailable so the menu never dead-ends.
try {
    [void](Invoke-WebRequest -Uri "$base/settings.json" -UseBasicParsing -TimeoutSec 5 -ErrorAction Stop)
} catch {
    if ($fallbackBase -and $fallbackBase -ne $base) {
        Write-Host "[WARN] $base is unreachable; using $fallbackBase." -ForegroundColor Yellow
        $base = $fallbackBase
        $env:STC_BASE_URL = $base
    }
}

$smbHost = ""
if ($settings -and $settings.SmbHost) { $smbHost = [string]$settings.SmbHost }
if (-not $smbHost) { try { $smbHost = ([Uri]$base).Host } catch { } }
$smbHostName = ""
if ($settings -and $settings.SmbHostName) { $smbHostName = [string]$settings.SmbHostName }
$smbUser = ""
if ($settings -and $settings.SmbUser) { $smbUser = [string]$settings.SmbUser }
$softwareShare = ""
if ($settings -and $settings.SoftwareShare) { $softwareShare = [string]$settings.SoftwareShare }
$sdiSubPath = ""
if ($settings -and $settings.SdiSubPath) { $sdiSubPath = [string]$settings.SdiSubPath }
$testingShare = ""
if ($settings -and $settings.TestingShare) { $testingShare = [string]$settings.TestingShare }
$testingSubPath = ""
if ($settings -and $settings.TestingSubPath) { $testingSubPath = [string]$settings.TestingSubPath }

function Test-Admin {
    try {
        $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
        $principal = New-Object Security.Principal.WindowsPrincipal($identity)
        return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch {
        return $false
    }
}

function Enable-SmbClientCompatibility {
    if (-not (Test-Admin)) {
        Write-Host "SMB compatibility needs an elevated PowerShell. Right-click PowerShell, choose 'Run as administrator', and run the tool again." -ForegroundColor Yellow
        return $false
    }

    try {
        Set-SmbClientConfiguration -RequireSecuritySignature $false -EnableSecuritySignature $false -EnableInsecureGuestLogons $true -Force -ErrorAction Stop | Out-Null
    } catch {
        Write-Host "Set-SmbClientConfiguration failed: $_" -ForegroundColor Yellow
    }

    $svc = 'HKLM:\SYSTEM\CurrentControlSet\Services\LanmanWorkstation\Parameters'
    foreach ($pair in @(
        @{ Name = 'RequireSecuritySignature'; Value = 0 },
        @{ Name = 'EnableSecuritySignature';  Value = 0 },
        @{ Name = 'AllowInsecureGuestAuth';   Value = 1 }
    )) {
        try { New-ItemProperty -Path $svc -Name $pair.Name -Value $pair.Value -PropertyType DWord -Force | Out-Null } catch { }
    }

    try {
        $pol = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\LanmanWorkstation'
        New-Item -Path $pol -Force | Out-Null
        New-ItemProperty -Path $pol -Name AllowInsecureGuestAuth -Value 1 -PropertyType DWord -Force | Out-Null
    } catch { }

    return $true
}

function Clear-StaleSmbSession {
    param([string[]]$HostName)

    foreach ($name in @($HostName)) {
        if ([string]::IsNullOrWhiteSpace($name)) { continue }
        Get-SmbMapping -ErrorAction SilentlyContinue |
            Where-Object { $_.RemotePath -like "\\$name\*" } |
            ForEach-Object { Remove-SmbMapping -RemotePath $_.RemotePath -Force -ErrorAction SilentlyContinue }
        net use "\\$name\IPC$" /delete /y 2>&1 | Out-Null
    }
}

function Mount-NetworkShare {
    $path = Read-Host "Enter full UNC share path (e.g., \\$smbHost\<share>)"
    if ($path -notmatch '^\\\\[^\\]+\\([^\\]+)$') {
        Write-Host "Invalid path. Include the share root, e.g. \\$smbHost\<share>" -ForegroundColor Red
        return
    }
    $shareName = $Matches[1]
    $path = $path.TrimEnd('\')

    $letter = (Read-Host "Map to a drive letter (optional, e.g. Z; press Enter to just open it)").Trim().TrimEnd(':').ToUpper()
    if ($letter -and $letter -notmatch '^[A-Z]$') {
        Write-Host "Drive letter must be a single letter A-Z." -ForegroundColor Red
        return
    }
    if ($letter -and (Test-Path -LiteralPath "${letter}:\")) {
        Write-Host "Drive ${letter}: is already in use." -ForegroundColor Red
        return
    }

    # Reuse an existing working session first, exactly like the WPF client.
    $hostCandidates = @($smbHost, $smbHostName) | Where-Object { $_ } | Select-Object -Unique
    foreach ($candidate in $hostCandidates) {
        $existing = "\\$candidate\$shareName"
        if (Test-Path -LiteralPath $existing -ErrorAction SilentlyContinue) {
            $target = if ($letter) {
                $mapped = & net.exe use "${letter}:" $existing /persistent:no 2>&1
                if ($LASTEXITCODE -ne 0) {
                    Write-Host "Could not map ${letter}: (code $LASTEXITCODE):" -ForegroundColor Red
                    $mapped | ForEach-Object { Write-Host "  $_" -ForegroundColor Red }
                    return
                }
                "${letter}:"
            } else {
                $existing
            }
            Write-Host "Mounted $existing at $target (existing session)" -ForegroundColor Green
            Start-Process "explorer.exe" $target
            return
        }
    }

    [void](Enable-SmbClientCompatibility)

    $cmd = if ($letter) {
        'net use {0}: "{1}" /user:guest "" /persistent:no' -f $letter, $path
    } else {
        'net use "{0}" /user:guest "" /persistent:no' -f $path
    }
    $output = & cmd.exe /d /c $cmd 2>&1

    # Clear a conflicting session only when Windows reports 1219.
    if (($output | Out-String) -match '1219|multiple connections') {
        Write-Host "A session with different credentials exists; clearing it and retrying..." -ForegroundColor Yellow
        Clear-StaleSmbSession -HostName @($smbHost, $smbHostName)
        $output = & cmd.exe /d /c $cmd 2>&1
    }

    if ($LASTEXITCODE -ne 0) {
        Write-Host "Guest mount failed (code $LASTEXITCODE):" -ForegroundColor Yellow
        $output | ForEach-Object { Write-Host "  $_" -ForegroundColor Yellow }

        $answer = Read-Host "Try a username/password instead? [y/N]"
        if ($answer -notmatch '^(?i)y') { return }

        $user = (Read-Host "Username [$smbUser]").Trim()
        if (-not $user) { $user = $smbUser }
        if ($user -match '\\') { $user = $user.Split('\')[-1] }
        if ($user -match '@') { $user = $user.Split('@')[0] }

        $secure = Read-Host "Password" -AsSecureString
        $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
        try { $password = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
        finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
        if (-not $password) {
            Write-Host "Password is required for an authenticated mount." -ForegroundColor Red
            return
        }

        $netArgs = @('use')
        if ($letter) { $netArgs += "${letter}:" }
        $netArgs += $path
        $netArgs += $password
        $netArgs += "/user:$user"
        $netArgs += '/persistent:no'

        $output = & net.exe @netArgs 2>&1
        if ($LASTEXITCODE -ne 0) {
            Write-Host "Mount failed (code $LASTEXITCODE):" -ForegroundColor Red
            $output | ForEach-Object { Write-Host "  $_" -ForegroundColor Red }
            return
        }
    }

    $target = if ($letter) { "${letter}:" } else { $path }
    if (-not (Test-Path -LiteralPath $target)) {
        Write-Host "Connected, but $target cannot be listed. The share may be empty or the account lacks access." -ForegroundColor Red
        return
    }

    Write-Host "Mounted $path at $target" -ForegroundColor Green
    Start-Process "explorer.exe" $target
}

function Open-SdiRepository {
    $candidates = @()
    foreach ($hostName in @($smbHost, $smbHostName)) {
        if (-not $hostName -or -not $softwareShare) { continue }
        $candidate = "\\$hostName\$softwareShare"
        if ($sdiSubPath) { $candidate = "$candidate\$sdiSubPath" }
        if ($candidates -notcontains $candidate) { $candidates += $candidate }
    }
    if ($candidates.Count -eq 0) {
        Write-Host "SDI repository is not configured; run setup.sh." -ForegroundColor Yellow
        return
    }
    $path = $candidates | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
    if (-not $path) {
        Write-Host "SDI share not reachable: $($candidates -join ', ')" -ForegroundColor Red
        return
    }
    $exe = Get-ChildItem -LiteralPath $path -Filter "SDI_x64_R*.exe" -File -ErrorAction SilentlyContinue |
           Sort-Object Name -Descending |
           Select-Object -First 1
    if ($exe) {
        Start-Process -FilePath $exe.FullName -WorkingDirectory $path
    } else {
        Start-Process "explorer.exe" $path
    }
}

$choice = Read-Host "Select an option [0-7, Q]"
switch ($choice) {
    '0' { iwr -useb "$base/launcher.ps1" | iex }
    '1' { $env:STC_PKG = 'minimal'; iwr -useb "$base/modules/installers.ps1" | iex }
    '2' { $env:STC_PKG = 'medium'; iwr -useb "$base/modules/installers.ps1" | iex }
    '3' { $env:STC_PKG = 'custom'; iwr -useb "$base/modules/installers.ps1" | iex }
    '4' { Write-Host "Opening Snappy Driver Installer repository (SMB)..." -ForegroundColor Yellow; Open-SdiRepository }
    '5' { iwr -useb "$base/modules/tweaks.ps1" | iex }
    '6' {
        Write-Host "Opening Hardware Stress Testing tools repository (SMB)..." -ForegroundColor Yellow
        $stressCandidates = @()
        foreach ($hostName in @($smbHost, $smbHostName)) {
            if (-not $hostName -or -not $testingShare) { continue }
            $candidate = "\\$hostName\$testingShare"
            if ($testingSubPath) { $candidate = "$candidate\$testingSubPath" }
            if ($stressCandidates -notcontains $candidate) { $stressCandidates += $candidate }
        }
        $stressPath = $stressCandidates | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
        if ($stressPath) {
            Start-Process "explorer.exe" $stressPath
        } else {
            Write-Host "SMB share unavailable; opening the HTTP repository instead." -ForegroundColor Yellow
            $relative = if ($testingSubPath) { $testingSubPath.Trim('/') + '/' } else { '' }
            Start-Process "$base/tools/$relative"
        }
    }
    '7' { Mount-NetworkShare }
    'Q' { exit }
    default { Write-Host "Invalid option." -ForegroundColor Red }
}
