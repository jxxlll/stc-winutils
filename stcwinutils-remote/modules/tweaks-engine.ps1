# STC WinUtil - shared tweak engine
#
# Dot-source this file, then call Invoke-Tweak / Invoke-TweakUndo for entries
# loaded from tweaks.json.  The WPF UI and the console tweaks module both use
# this engine so behaviour stays identical between the two front-ends.
#
# A tweak entry may contain any of:
#   Registry   - array of { Path, Name, Value, Type }
#   Services   - array of { Name, StartupType, Stop }
#   Script     - array of PowerShell statements to apply
#   UndoScript - array of PowerShell statements to undo script-only changes
#   PowerPlan  - "Ultimate" convenience handler
#   RequiresAdmin / RestartExplorer / Category / Name / Description
#
# Before changing anything the engine snapshots the affected registry values
# and service startup types under
#   %LOCALAPPDATA%\STCWinUtil\tweak-backups\<Id>.json
# Invoke-TweakUndo restores that snapshot, so a tweak can be rolled back even
# when the original value did not exist at all.

function Test-TweakAdmin {
    try {
        $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
        $principal = New-Object Security.Principal.WindowsPrincipal($identity)
        return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch {
        return $false
    }
}

function Get-TweakBackupRoot {
    $base = [string]$env:LOCALAPPDATA
    if ([string]::IsNullOrWhiteSpace($base)) {
        $base = [Environment]::GetFolderPath('LocalApplicationData')
    }
    if ([string]::IsNullOrWhiteSpace($base)) {
        $base = [string]$env:TEMP
    }
    $root = Join-Path $base 'STCWinUtil\tweak-backups'
    if (-not (Test-Path -LiteralPath $root)) {
        New-Item -ItemType Directory -Path $root -Force | Out-Null
    }
    return $root
}

function Get-TweakBackupPath {
    param([Parameter(Mandatory)] [string]$Id)
    $safe = ($Id -replace '[^A-Za-z0-9_.-]', '_')
    return (Join-Path (Get-TweakBackupRoot) "$safe.json")
}

function Get-TweakIdsWithBackup {
    $root = Get-TweakBackupRoot
    return @(Get-ChildItem -LiteralPath $root -Filter '*.json' -File -ErrorAction SilentlyContinue |
        ForEach-Object { $_.BaseName })
}

function ConvertTo-TweakRegistryValue {
    param(
        [object]$Value,
        [string]$Type
    )

    switch ($Type) {
        'DWord' {
            # DWORD is unsigned in the registry; -1 is the normal way to write
            # 0xFFFFFFFF through Set-ItemProperty.
            return [int][System.BitConverter]::ToInt32([System.BitConverter]::GetBytes([uint32]$Value), 0)
        }
        'QWord' { return [int64]$Value }
        'Binary' {
            $bytes = @()
            foreach ($item in @($Value)) {
                if ($null -eq $item) { continue }
                $bytes += [byte]$item
            }
            return ,([byte[]]$bytes)
        }
        'MultiString' { return [string[]]@($Value | ForEach-Object { [string]$_ }) }
        'ExpandString' { return [string]$Value }
        default { return [string]$Value }
    }
}

function Backup-TweakState {
    param([Parameter(Mandatory)] [object]$Tweak)

    $registry = if ($null -ne $Tweak.Registry) { @($Tweak.Registry) } else { @() }
    $services = if ($null -ne $Tweak.Services) { @($Tweak.Services) } else { @() }
    if ($registry.Count -eq 0 -and $services.Count -eq 0) {
        # Script-only tweak: the UndoScript is the rollback path.
        return $null
    }

    $path = Get-TweakBackupPath -Id ([string]$Tweak.Id)
    if (Test-Path -LiteralPath $path) {
        # Keep the first snapshot: that is the true original state.
        return $path
    }

    $state = [ordered]@{
        Id         = [string]$Tweak.Id
        Captured   = (Get-Date).ToString('o')
        Registry   = @()
        Services   = @()
    }

    foreach ($entry in $registry) {
        if (-not $entry -or [string]::IsNullOrWhiteSpace([string]$entry.Path)) { continue }
        $existed = $false
        $value = $null
        $kind = $null

        if (Test-Path -LiteralPath ([string]$entry.Path)) {
            try {
                $key = Get-Item -LiteralPath ([string]$entry.Path) -ErrorAction Stop
                $names = @($key.GetValueNames())
                if ($names -contains [string]$entry.Name) {
                    $existed = $true
                    $value = $key.GetValue([string]$entry.Name, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
                    $kind = $key.GetValueKind([string]$entry.Name).ToString()
                }
            } catch {
                # Treat unreadable keys as "value did not exist".
                $existed = $false
            }
        }

        $state.Registry += [ordered]@{
            Path    = [string]$entry.Path
            Name    = [string]$entry.Name
            Existed = $existed
            Value   = $value
            Kind    = $kind
        }
    }

    foreach ($spec in $services) {
        if (-not $spec -or [string]::IsNullOrWhiteSpace([string]$spec.Name)) { continue }
        $svc = Get-Service -Name ([string]$spec.Name) -ErrorAction SilentlyContinue
        if ($svc) {
            $state.Services += [ordered]@{
                Name        = [string]$spec.Name
                Existed     = $true
                StartupType = $svc.StartType.ToString()
                Status      = $svc.Status.ToString()
            }
        } else {
            $state.Services += [ordered]@{
                Name    = [string]$spec.Name
                Existed = $false
            }
        }
    }

    $state | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $path -Encoding UTF8
    return $path
}

function Set-TweakRegistryValue {
    param([Parameter(Mandatory)] [object]$Entry)

    if ([string]::IsNullOrWhiteSpace([string]$Entry.Path)) { return }
    if (-not (Test-Path -LiteralPath ([string]$Entry.Path))) {
        New-Item -Path ([string]$Entry.Path) -Force -ErrorAction Stop | Out-Null
    }

    $type = 'String'
    if ($Entry.Type) { $type = [string]$Entry.Type }
    $value = ConvertTo-TweakRegistryValue -Value $Entry.Value -Type $type
    Set-ItemProperty -LiteralPath ([string]$Entry.Path) -Name ([string]$Entry.Name) -Value $value -Type $type -Force -ErrorAction Stop
}

function Set-TweakServiceState {
    param(
        [Parameter(Mandatory)] [object]$Spec,
        [scriptblock]$Log = { param($m, $l) Write-Host $m }
    )

    $name = [string]$Spec.Name
    if ([string]::IsNullOrWhiteSpace($name)) { return }

    $svc = Get-Service -Name $name -ErrorAction SilentlyContinue
    if (-not $svc) {
        & $Log "Service $name is not present on this system; skipping." 'WARN'
        return
    }

    try {
        if ($Spec.Stop -eq $true -or [string]$Spec.StartupType -eq 'Disabled') {
            if ($svc.Status -ne 'Stopped') {
                Stop-Service -Name $name -Force -ErrorAction Stop
            }
        }
        if (-not [string]::IsNullOrWhiteSpace([string]$Spec.StartupType)) {
            Set-Service -Name $name -StartupType ([string]$Spec.StartupType) -ErrorAction Stop
        }
    } catch {
        throw "Service $name : $($_.Exception.Message)"
    }
}

function Set-TweakUltimatePowerPlan {
    $template = '8c5e7fda-e8bf-4a96-9a0f-9e454973b8d9'
    $stateDir = Join-Path $env:LOCALAPPDATA 'STCWinUtil'
    $stateFile = Join-Path $stateDir 'ultimate-plan.txt'

    $list = @(powercfg -list 2>&1)
    if ($LASTEXITCODE -ne 0) {
        throw "powercfg -list failed: $($list -join ' ')"
    }

    $guid = $null
    if (Test-Path -LiteralPath $stateFile) {
        $cached = [string](Get-Content -LiteralPath $stateFile -Raw -ErrorAction SilentlyContinue)
        $cached = $cached.Trim()
        if ($cached -match '^[0-9a-fA-F-]{36}$' -and ($list -match [regex]::Escape($cached))) {
            $guid = $cached
        }
    }

    if (-not $guid) {
        # Do not search by scheme name: "Ultimate Performance" is localized.
        $dup = @(powercfg -duplicatescheme $template 2>&1)
        if ($LASTEXITCODE -ne 0) {
            throw "powercfg -duplicatescheme failed: $($dup -join ' ')"
        }
        $match = [regex]::Match(($dup -join ' '), '([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})')
        if (-not $match.Success) {
            throw 'Could not determine the Ultimate Performance power scheme GUID.'
        }
        $guid = $match.Groups[1].Value
    }

    New-Item -ItemType Directory -Path $stateDir -Force -ErrorAction SilentlyContinue | Out-Null
    Set-Content -LiteralPath $stateFile -Value $guid -Encoding ASCII -ErrorAction SilentlyContinue

    $activate = @(powercfg -setactive $guid 2>&1)
    if ($LASTEXITCODE -ne 0) {
        throw "powercfg -setactive failed: $($activate -join ' ')"
    }
}

function Invoke-TweakScripts {
    param(
        [object[]]$Scripts,
        [scriptblock]$Log = { param($m, $l) Write-Host $m }
    )

    foreach ($code in @($Scripts)) {
        if ([string]::IsNullOrWhiteSpace([string]$code)) { continue }

        # Each statement runs in its own scope.  Native commands are written
        # with explicit $LASTEXITCODE checks in tweaks.json.
        $ErrorActionPreference = 'Stop'
        $output = & ([scriptblock]::Create([string]$code)) 2>&1
        foreach ($line in @($output)) {
            if ($null -ne $line -and "$line" -ne '') {
                & $Log ([string]$line) 'INFO'
            }
        }
    }
}

function Invoke-Tweak {
    param(
        [Parameter(Mandatory)] [object]$Tweak,
        [scriptblock]$Log = { param($m, $l) Write-Host $m }
    )

    $result = [pscustomobject]@{
        Id      = [string]$Tweak.Id
        Name    = [string]$Tweak.Name
        Success = $false
        Message = ''
    }

    try {
        if ($Tweak.RequiresAdmin -eq $true -and -not (Test-TweakAdmin)) {
            throw 'Administrator rights are required for this tweak.'
        }

        $backup = Backup-TweakState -Tweak $Tweak
        if ($backup) {
            & $Log "Saved original state for $($Tweak.Name)." 'INFO'
        }

        foreach ($entry in @($Tweak.Registry)) {
            if (-not $entry) { continue }
            Set-TweakRegistryValue -Entry $entry
        }

        foreach ($spec in @($Tweak.Services)) {
            if (-not $spec) { continue }
            Set-TweakServiceState -Spec $spec -Log $Log
        }

        if ([string]$Tweak.PowerPlan -eq 'Ultimate') {
            Set-TweakUltimatePowerPlan
        }

        Invoke-TweakScripts -Scripts @($Tweak.Script) -Log $Log

        $result.Success = $true
        $result.Message = 'Applied successfully.'
    } catch {
        $result.Message = $_.Exception.Message
    }

    return $result
}

function Restore-TweakState {
    param(
        [Parameter(Mandatory)] [object]$Tweak,
        [scriptblock]$Log = { param($m, $l) Write-Host $m }
    )

    $path = Get-TweakBackupPath -Id ([string]$Tweak.Id)
    if (-not (Test-Path -LiteralPath $path)) { return $false }

    $state = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json

    foreach ($entry in @($state.Registry)) {
        if (-not $entry) { continue }
        if ($entry.Existed -eq $true) {
            if (-not (Test-Path -LiteralPath ([string]$entry.Path))) {
                New-Item -Path ([string]$entry.Path) -Force -ErrorAction Stop | Out-Null
            }
            $value = ConvertTo-TweakRegistryValue -Value $entry.Value -Type ([string]$entry.Kind)
            Set-ItemProperty -LiteralPath ([string]$entry.Path) -Name ([string]$entry.Name) -Value $value -Type ([string]$entry.Kind) -Force -ErrorAction Stop
            & $Log "Restored $($entry.Path)\$($entry.Name)." 'INFO'
        } else {
            if (Test-Path -LiteralPath ([string]$entry.Path)) {
                Remove-ItemProperty -LiteralPath ([string]$entry.Path) -Name ([string]$entry.Name) -ErrorAction SilentlyContinue
                & $Log "Removed $($entry.Path)\$($entry.Name) (it did not exist before)." 'INFO'
            }
        }
    }

    foreach ($svc in @($state.Services)) {
        if (-not $svc -or $svc.Existed -ne $true) { continue }
        $service = Get-Service -Name ([string]$svc.Name) -ErrorAction SilentlyContinue
        if (-not $service) { continue }
        try {
            Set-Service -Name ([string]$svc.Name) -StartupType ([string]$svc.StartupType) -ErrorAction Stop
            if ([string]$svc.Status -eq 'Running') {
                Start-Service -Name ([string]$svc.Name) -ErrorAction Stop
            } elseif ([string]$svc.Status -eq 'Stopped' -and $service.Status -ne 'Stopped') {
                Stop-Service -Name ([string]$svc.Name) -Force -ErrorAction SilentlyContinue
            }
            & $Log "Restored service $($svc.Name) ($($svc.StartupType), was $($svc.Status))." 'INFO'
        } catch {
            throw "Could not restore service $($svc.Name): $($_.Exception.Message)"
        }
    }

    return $true
}

function Invoke-TweakUndo {
    param(
        [Parameter(Mandatory)] [object]$Tweak,
        [scriptblock]$Log = { param($m, $l) Write-Host $m }
    )

    $result = [pscustomobject]@{
        Id      = [string]$Tweak.Id
        Name    = [string]$Tweak.Name
        Success = $false
        Message = ''
    }

    try {
        if ($Tweak.RequiresAdmin -eq $true -and -not (Test-TweakAdmin)) {
            throw 'Administrator rights are required to undo this tweak.'
        }

        $restored = Restore-TweakState -Tweak $Tweak -Log $Log
        Invoke-TweakScripts -Scripts @($Tweak.UndoScript) -Log $Log

        if (-not $restored -and -not $Tweak.UndoScript) {
            throw 'No saved backup or undo script exists for this tweak.'
        }

        if ($restored) {
            Remove-Item -LiteralPath (Get-TweakBackupPath -Id ([string]$Tweak.Id)) -Force -ErrorAction SilentlyContinue
        }

        $result.Success = $true
        $result.Message = 'Reverted successfully.'
    } catch {
        $result.Message = $_.Exception.Message
    }

    return $result
}

function New-TweakRestorePoint {
    param([string]$Description = 'STC WinUtil - before applying tweaks')

    if (-not (Test-TweakAdmin)) {
        throw 'Administrator rights are required to create a restore point.'
    }

    # Allow more than one checkpoint per day, otherwise Windows silently skips
    # the request during a repair session.
    $srKey = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\SystemRestore'
    if (-not (Test-Path -LiteralPath $srKey)) {
        New-Item -Path $srKey -Force | Out-Null
    }
    Set-ItemProperty -LiteralPath $srKey -Name 'SystemRestorePointCreationFrequency' -Value 0 -Type DWord -Force -ErrorAction SilentlyContinue

    try {
        Enable-ComputerRestore -Drive "$env:SystemDrive\" -ErrorAction SilentlyContinue
    } catch {
        # Group policy or an unsupported edition may block this; the Checkpoint
        # call below produces the useful error message.
    }

    try {
        Checkpoint-Computer -Description $Description -RestorePointType 'MODIFY_SETTINGS' -ErrorAction Stop
    } catch {
        throw "Could not create a restore point: $($_.Exception.Message)"
    }
}

function Restart-TweakExplorer {
    try {
        Stop-Process -Name explorer -Force -ErrorAction Stop
        Start-Sleep -Seconds 2
        if (-not (Get-Process -Name explorer -ErrorAction SilentlyContinue)) {
            Start-Process 'explorer.exe'
        }
        return $true
    } catch {
        return $false
    }
}

function Invoke-TweakBatch {
    param(
        [Parameter(Mandatory)] [object[]]$Tweaks,
        [scriptblock]$Log = { param($m, $l) Write-Host $m }
    )

    $applied = 0
    $failed = 0
    $restartExplorer = $false

    foreach ($tweak in $Tweaks) {
        & $Log "Applying tweak: $($tweak.Name)" 'TWEAK'
        $result = Invoke-Tweak -Tweak $tweak -Log $Log
        if ($result.Success) {
            $applied++
            & $Log "Applied: $($result.Name)" 'SUCCESS'
            if ($tweak.RestartExplorer -eq $true) { $restartExplorer = $true }
        } else {
            $failed++
            & $Log "Failed: $($result.Name) - $($result.Message)" 'ERROR'
        }
    }

    if ($restartExplorer) {
        & $Log 'Restarting File Explorer to apply shell tweaks...' 'INFO'
        Restart-TweakExplorer | Out-Null
    }

    & $Log "Tweak batch completed: $applied applied, $failed failed." 'SUCCESS'
    return [pscustomobject]@{
        Applied = $applied
        Failed  = $failed
    }
}
