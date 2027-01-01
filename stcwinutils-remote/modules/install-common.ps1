# STC WinUtil - shared installer helpers
#
# Dot-source this file.  The WPF background installer and modules/installers.ps1
# both use it so an installer that reports success without actually installing
# (VLC 3.0.24 is the known case) is detected and reported as a failure.

function Invoke-StcDownload {
    <#
    .SYNOPSIS
        Streams a file to disk while reporting real byte-level progress.
    .DESCRIPTION
        Invoke-WebRequest only exposes a host progress bar and is much slower
        when that bar is enabled.  This helper uses HttpWebRequest and emits
        percentage callbacks that the WPF UI can render on its own ProgressBar.
    #>
    param(
        [Parameter(Mandatory)] [string]$Uri,
        [Parameter(Mandatory)] [string]$OutFile,
        [scriptblock]$Progress,
        [int]$TimeoutSec = 300
    )

    $request = [System.Net.HttpWebRequest]::Create($Uri)
    $userAgent = 'STCWinUtil/1.0'
    if ($script:Settings -and $script:Settings.UserAgent) { $userAgent = [string]$script:Settings.UserAgent }
    $request.UserAgent = $userAgent
    $request.Timeout = $TimeoutSec * 1000
    $request.ReadWriteTimeout = 60000
    $request.AllowAutoRedirect = $true

    $response = $null
    $stream = $null
    $file = $null
    $part = "$OutFile.part"
    $moved = $false
    try {
        if (Test-Path -LiteralPath $part) {
            Remove-Item -LiteralPath $part -Force -ErrorAction SilentlyContinue
        }

        $response = $request.GetResponse()
        $total = [long]$response.ContentLength
        $stream = $response.GetResponseStream()

        $dir = Split-Path -Parent $OutFile
        if ($dir -and -not (Test-Path -LiteralPath $dir)) {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
        }
        $file = [System.IO.File]::Open($part, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)

        $buffer = New-Object byte[] 262144
        $received = [long]0
        $lastPercent = -1
        $lastReport = [DateTime]::MinValue

        while (($read = $stream.Read($buffer, 0, $buffer.Length)) -gt 0) {
            $file.Write($buffer, 0, $read)
            $received += [long]$read

            if ($Progress) {
                $percent = -1
                if ($total -gt 0) {
                    $percent = [int][Math]::Floor(($received * 100.0) / $total)
                    if ($percent -gt 100) { $percent = 100 }
                }
                $now = [DateTime]::UtcNow
                if ($percent -ne $lastPercent -or ($now - $lastReport).TotalMilliseconds -ge 500) {
                    $lastPercent = $percent
                    $lastReport = $now
                    & $Progress $percent $received $total
                }
            }
        }

        if ($total -gt 0 -and $received -ne $total) {
            throw "Download ended early ($received of $total bytes)."
        }
        if ($total -le 0) { $total = $received }
        if ($Progress) { & $Progress 100 $received $total }

        # Publish only a fully received file, so an interrupted 2 GB ISO
        # download cannot be mistaken for a complete installer next run.
        $file.Dispose()
        $file = $null
        Move-Item -LiteralPath $part -Destination $OutFile -Force -ErrorAction Stop
        $moved = $true
    } finally {
        if ($file) { $file.Dispose() }
        if ($stream) { $stream.Dispose() }
        if ($response) { $response.Dispose() }
        if (-not $moved -and (Test-Path -LiteralPath $part)) {
            Remove-Item -LiteralPath $part -Force -ErrorAction SilentlyContinue
        }
    }

    $item = Get-Item -LiteralPath $OutFile -ErrorAction Stop
    return [pscustomobject]@{ Path = $OutFile; Size = [long]$item.Length }
}

function ConvertTo-StcVersion {
    param([string]$Text)

    if ([string]::IsNullOrWhiteSpace($Text)) { return $null }
    $match = [regex]::Match($Text, '\d+(?:\.\d+){1,3}')
    if (-not $match.Success) { return $null }
    try { return [version]$match.Value } catch { return $null }
}

function Get-AppInstallState {
    param([Parameter(Mandatory)] [object]$App)

    $state = [pscustomobject]@{
        Installed   = $false
        RegistryHit = $false
        FileHit     = $false
        Version     = $null
        VersionOk   = $true
        Path        = $null
    }

    # No detection block: the caller can only trust the exit code.
    if (-not $App.Detect) { return $state }

    foreach ($key in @($App.Detect.Registry)) {
        if ([string]::IsNullOrWhiteSpace([string]$key)) { continue }
        $item = Get-Item -LiteralPath ([string]$key) -ErrorAction SilentlyContinue
        if ($item) {
            # A shared registry key (for example Office Click-to-Run) can exist
            # for several products.  RegistryMatch narrows the hit to the value
            # that identifies this specific app.
            $valueOk = $true
            if ($App.Detect.RegistryValue) {
                $expected = [string]$App.Detect.RegistryMatch
                if (-not [string]::IsNullOrWhiteSpace($expected)) {
                    $actual = ''
                    try { $actual = [string]$item.GetValue([string]$App.Detect.RegistryValue) } catch { }
                    $valueOk = ($actual -match $expected)
                }
            }
            if (-not $valueOk) { continue }

            $state.RegistryHit = $true
            if ($App.Detect.VersionValue) {
                try { $state.Version = [string]$item.GetValue([string]$App.Detect.VersionValue) } catch { }
            }
            break
        }
    }

    # MSI products register under their ProductCode, which changes between
    # major versions.  Fall back to matching DisplayName in the Uninstall keys
    # so an updated installer is still detected as installed.
    if (-not $state.RegistryHit -and $App.Detect.DisplayName) {
        $patterns = @($App.Detect.DisplayName)
        $roots = @(
            'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall',
            'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall',
            'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'
        )

        :uninstallSearch foreach ($root in $roots) {
            if (-not (Test-Path -LiteralPath $root)) { continue }
            foreach ($key in @(Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue)) {
                try { $display = [string]$key.GetValue('DisplayName') } catch { continue }
                if ([string]::IsNullOrWhiteSpace($display)) { continue }

                foreach ($pattern in $patterns) {
                    if ($display -like [string]$pattern) {
                        $state.RegistryHit = $true
                        if ($App.Detect.VersionValue) {
                            try { $state.Version = [string]$key.GetValue([string]$App.Detect.VersionValue) } catch { }
                        }
                        break uninstallSearch
                    }
                }
            }
        }
    }

    foreach ($file in @($App.Detect.Files)) {
        if ([string]::IsNullOrWhiteSpace([string]$file)) { continue }
        $expanded = [Environment]::ExpandEnvironmentVariables([string]$file)
        if (Test-Path -LiteralPath $expanded -PathType Leaf) {
            $state.FileHit = $true
            $state.Path = $expanded
            break
        }
    }

    $mode = 'any'
    if ($App.Detect.Mode) { $mode = [string]$App.Detect.Mode }

    # MinVersion separates product generations that share the same executable
    # path, such as Office 2021 and Office LTSC 2024.
    if ($App.Detect.MinVersion) {
        $minimum = ConvertTo-StcVersion ([string]$App.Detect.MinVersion)
        if ($minimum) {
            $actual = ConvertTo-StcVersion ([string]$state.Version)
            $state.VersionOk = [bool]($actual -and $actual -ge $minimum)
        }
    }

    if ($mode -eq 'all') {
        # "all" means the uninstall entry AND the executable must exist.  A
        # leftover uninstall key with no executable is a broken install.
        $state.Installed = ($state.RegistryHit -and $state.FileHit -and $state.VersionOk)
    } else {
        $state.Installed = (($state.RegistryHit -or $state.FileHit) -and $state.VersionOk)
    }

    return $state
}

function Get-StcUninstallIndex {
    # One pass over the Uninstall keys, shared by every app without a Detect
    # block.  Keys are normalized DisplayName; values hold the raw name/version.
    $index = @{}
    $roots = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall',
        'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'
    )
    foreach ($root in $roots) {
        if (-not (Test-Path -LiteralPath $root)) { continue }
        foreach ($key in @(Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue)) {
            try {
                $display = [string]$key.GetValue('DisplayName')
                if ([string]::IsNullOrWhiteSpace($display)) { continue }
                $version = ''
                try { $version = [string]$key.GetValue('DisplayVersion') } catch { }
                $norm = $display.Trim().ToLowerInvariant()
                if (-not $index.ContainsKey($norm)) {
                    $index[$norm] = @{ Display = $display.Trim(); Version = $version }
                }
            } catch { }
        }
    }
    return $index
}

function Find-StcUninstallEntry {
    param(
        [string]$AppName,
        [hashtable]$Index
    )
    if ([string]::IsNullOrWhiteSpace($AppName) -or -not $Index) { return $null }
    $needle = ([string]$AppName).Trim().ToLowerInvariant()
    if (-not $needle) { return $null }
    if ($Index.ContainsKey($needle)) { return $Index[$needle] }
    foreach ($entry in $Index.Values) {
        $display = ([string]$entry.Display).ToLowerInvariant()
        if (-not $display.StartsWith($needle)) { continue }
        $tail = $display.Substring($needle.Length)
        if ($tail -match '^\s*(v?[\d(]|-\s*\d|x64|x86|version\b)') { return $entry }
    }
    return $null
}

function Get-StcInstalledSnapshot {
    param(
        [Parameter(Mandatory)] [object]$App,
        [hashtable]$UninstallIndex
    )

    $installed = $false
    $versionText = ''
    if ($App.Detect) {
        try {
            $state = Get-AppInstallState -App $App
            if ($state.Installed) { $installed = $true }
            elseif (($state.RegistryHit -or $state.FileHit) -and -not $state.VersionOk) { $installed = $true }
            if ($state.Version) { $versionText = [string]$state.Version }
        } catch { }
    } elseif ($UninstallIndex) {
        $hit = Find-StcUninstallEntry -AppName ([string]$App.Name) -Index $UninstallIndex
        if ($hit) {
            $installed = $true
            $versionText = [string]$hit.Version
            if (-not $versionText) {
                $match = [regex]::Match([string]$hit.Display, '\d+(?:\.\d+){1,3}')
                if ($match.Success) { $versionText = $match.Value }
            }
        }
    }
    return [pscustomobject]@{ Installed = $installed; Version = $versionText }
}

function Test-AppConflict {
    <#
    .SYNOPSIS
        Detects a different product that cannot coexist with the requested app.
    .DESCRIPTION
        Uses the catalog's Conflict block.  Click-to-Run products are read from
        a shared registry value and checked against an allow-list; MSI Office
        products are found through GUID-keyed uninstall entries.  This lets the
        Office LTSC 2024 entry refuse to install over Office 2021 or Microsoft
        365 while still allowing Visio/Project 2024 to coexist.
    #>
    param([Parameter(Mandatory)] [object]$App)

    $rule = $App.Conflict
    if (-not $rule) {
        return [pscustomobject]@{ Conflict = $false; Message = $null; Details = @() }
    }

    $details = New-Object System.Collections.Generic.List[string]

    foreach ($key in @($rule.Registry)) {
        if ([string]::IsNullOrWhiteSpace([string]$key)) { continue }
        $item = Get-Item -LiteralPath ([string]$key) -ErrorAction SilentlyContinue
        if (-not $item) { continue }

        $valueName = [string]$rule.RegistryValue
        if ([string]::IsNullOrWhiteSpace($valueName)) { continue }

        $raw = ''
        try { $raw = [string]$item.GetValue($valueName) } catch { }
        if ([string]::IsNullOrWhiteSpace($raw)) { continue }

        $allowed = @($rule.Allow)
        foreach ($id in @($raw -split '[,;]')) {
            $trimmed = $id.Trim()
            if ([string]::IsNullOrWhiteSpace($trimmed)) { continue }

            $isAllowed = $false
            foreach ($pattern in $allowed) {
                if ([string]::IsNullOrWhiteSpace([string]$pattern)) { continue }
                if ($trimmed -like [string]$pattern) { $isAllowed = $true; break }
            }
            if (-not $isAllowed) {
                [void]$details.Add("Click-to-Run product '$trimmed'")
            }
        }
    }

    $patterns = @($rule.MsiDisplayName)
    if ($patterns.Count -gt 0) {
        $roots = @(
            'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall',
            'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'
        )
        foreach ($root in $roots) {
            if (-not (Test-Path -LiteralPath $root)) { continue }
            foreach ($key in @(Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue)) {
                # Office MSI products register under a {ProductCode} key;
                # Click-to-Run entries use product-release names instead.
                if ($key.PSChildName -notmatch '^\{[0-9A-Fa-f-]{36}\}$') { continue }
                try { $display = [string]$key.GetValue('DisplayName') } catch { continue }
                if ([string]::IsNullOrWhiteSpace($display)) { continue }

                foreach ($pattern in $patterns) {
                    if ($display -like [string]$pattern) {
                        [void]$details.Add("MSI Office '$display'")
                        break
                    }
                }
            }
        }
    }

    if ($details.Count -eq 0) {
        return [pscustomobject]@{ Conflict = $false; Message = $null; Details = @() }
    }

    $message = [string]$rule.Message
    if ([string]::IsNullOrWhiteSpace($message)) {
        $message = "A conflicting version of $($App.Name) is already installed."
    }
    return [pscustomobject]@{
        Conflict = $true
        Message  = "$message Found: $($details -join '; ')"
        Details  = @($details)
    }
}

function Remove-BrokenAppInstall {
    param(
        [Parameter(Mandatory)] [object]$App,
        [scriptblock]$Log = { param($m, $l) Write-Host $m }
    )

    if (-not $App.Detect -or (-not $App.Detect.Registry -and -not $App.Detect.DisplayName)) { return $false }

    foreach ($key in @($App.Detect.Registry)) {
        if ([string]::IsNullOrWhiteSpace([string]$key)) { continue }
        $item = Get-Item -LiteralPath ([string]$key) -ErrorAction SilentlyContinue
        if (-not $item) { continue }

        $product = Split-Path -Leaf $item.Name
        $uninstall = $null
        try { $uninstall = [string]$item.GetValue('UninstallString') } catch { }

        if ($product -match '^\{[0-9A-Fa-f-]{36}\}$') {
            & $Log "Removing broken $($App.Name) installation ($product)..." 'INSTALL'
            $proc = Start-Process -FilePath 'msiexec.exe' -ArgumentList "/x $product /qn /norestart" -PassThru -Wait
            & $Log "Uninstall exited with code $($proc.ExitCode)." 'INSTALL'
            return $true
        }

        if ($uninstall -match 'msiexec') {
            $guid = [regex]::Match($uninstall, '\{[0-9A-Fa-f-]{36}\}').Value
            if ($guid) {
                & $Log "Removing broken $($App.Name) installation ($guid)..." 'INSTALL'
                $proc = Start-Process -FilePath 'msiexec.exe' -ArgumentList "/x $guid /qn /norestart" -PassThru -Wait
                & $Log "Uninstall exited with code $($proc.ExitCode)." 'INSTALL'
                return $true
            }
        }
    }

    # ProductCode key changes between major versions: find the MSI by name.
    if ($App.Detect.DisplayName) {
        $patterns = @($App.Detect.DisplayName)
        $roots = @(
            'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall',
            'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall',
            'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'
        )

        :uninstallSearch foreach ($root in $roots) {
            if (-not (Test-Path -LiteralPath $root)) { continue }
            foreach ($key in @(Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue)) {
                try { $display = [string]$key.GetValue('DisplayName') } catch { continue }
                if ([string]::IsNullOrWhiteSpace($display)) { continue }

                foreach ($pattern in $patterns) {
                    if ($display -notlike [string]$pattern) { continue }
                    $product = [string]$key.PSChildName
                    if ($product -match '^\{[0-9A-Fa-f-]{36}\}$') {
                        & $Log "Removing broken $($App.Name) installation ($product)..." 'INSTALL'
                        $proc = Start-Process -FilePath 'msiexec.exe' -ArgumentList "/x $product /qn /norestart" -PassThru -Wait
                        & $Log "Uninstall exited with code $($proc.ExitCode)." 'INSTALL'
                        return $true
                    }
                    break uninstallSearch
                }
            }
        }
    }

    return $false
}

function Resolve-StcWinget {
    $cmd = Get-Command winget.exe -ErrorAction SilentlyContinue
    if (-not $cmd) { $cmd = Get-Command winget -ErrorAction SilentlyContinue }
    if ($cmd -and $cmd.Source) { return [string]$cmd.Source }

    # The WindowsApps execution alias is not always on PATH in an elevated
    # 32-bit PowerShell session.
    if ($env:LOCALAPPDATA) {
        $alias = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\winget.exe'
        if (Test-Path -LiteralPath $alias) { return $alias }
    }
    return $null
}

function Invoke-WingetInstall {
    param(
        [Parameter(Mandatory)] [object]$App,
        [scriptblock]$Log = { param($m, $l) Write-Host $m },
        [switch]$Force
    )

    $name = [string]$App.Name
    $id = [string]$App.WingetId
    if ([string]::IsNullOrWhiteSpace($id)) {
        throw "$name has no winget package id."
    }

    $winget = Resolve-StcWinget
    if (-not $winget) {
        throw "winget is not available on this PC. Install 'App Installer' from the Microsoft Store and retry."
    }

    $verb = 'install'
    if ($Force) { $verb = 'upgrade' }
    $arguments = @($verb)
    if ($id -like 'msstore:*') {
        # Store product IDs are not CAR (winget) package ids.
        $arguments += @('--id', $id.Substring('msstore:'.Length), '--source', 'msstore')
    } else {
        $arguments += @('--id', $id, '--exact')
    }
    $arguments += @('--silent', '--accept-package-agreements', '--accept-source-agreements')

    if ($Force) { & $Log "Upgrading $name from winget ($id)..." 'INSTALL' }
    else { & $Log "Installing $name from winget ($id)..." 'INSTALL' }
    $output = & $winget @arguments 2>&1
    $code = $LASTEXITCODE
    foreach ($line in @($output)) {
        $text = "$line".Trim()
        if ($text) { & $Log $text 'WINGET' }
    }

    $joined = ($output | Out-String)
    if ($code -eq 0) {
        if ($Force) {
            & $Log "$name upgraded from winget." 'SUCCESS'
            return [pscustomobject]@{ Success = $true; Skipped = $false; ExitCode = 0; Message = 'Upgraded from winget.' }
        }
        & $Log "$name installed from winget." 'SUCCESS'
        return [pscustomobject]@{ Success = $true; Skipped = $false; ExitCode = 0; Message = 'Installed from winget.' }
    }

    if ($joined -match '(?i)already installed|found an existing package|no applicable (installer|update)|no newer package') {
        & $Log "$name is already installed (winget)." 'SUCCESS'
        return [pscustomobject]@{ Success = $true; Skipped = $true; ExitCode = $code; Message = 'Already installed (winget).' }
    }

    throw "winget could not install $name (exit $code). See the log above."
}

function Invoke-MsixInstall {
    param(
        [Parameter(Mandatory)] [object]$App,
        [Parameter(Mandatory)] [string]$InstallerPath,
        [scriptblock]$Log = { param($m, $l) Write-Host $m }
    )

    $name = [string]$App.Name
    & $Log "Installing $name (MSIX)..." 'INSTALL'
    try {
        Add-AppxPackage -Path $InstallerPath -ErrorAction Stop
        & $Log "$name installed." 'SUCCESS'
        return [pscustomobject]@{ Success = $true; Skipped = $false; ExitCode = 0; Message = 'Installed (MSIX).' }
    } catch {
        $message = "$_"
        if ($message -match '0x80073CFB|already installed|higher version') {
            & $Log "$name is already installed (MSIX)." 'SUCCESS'
            return [pscustomobject]@{ Success = $true; Skipped = $true; ExitCode = 0; Message = 'Already installed (MSIX).' }
        }
        throw "MSIX installation of $name failed: $message"
    }
}

function Invoke-ArchiveInstall {
    param(
        [Parameter(Mandatory)] [object]$App,
        [Parameter(Mandatory)] [string]$InstallerPath,
        [scriptblock]$Log = { param($m, $l) Write-Host $m }
    )

    $name = [string]$App.Name
    $safeName = ($name -replace '[^A-Za-z0-9._ -]', '') -replace '\s+', ' '
    $root = Join-Path $env:ProgramData 'STCWinUtil\apps'
    try {
        New-Item -ItemType Directory -Path $root -Force -ErrorAction Stop | Out-Null
    } catch {
        $root = Join-Path $env:LOCALAPPDATA 'STCWinUtil\apps'
        New-Item -ItemType Directory -Path $root -Force | Out-Null
    }
    $target = Join-Path $root $safeName.Trim()

    if (Test-Path -LiteralPath $target) {
        Remove-Item -LiteralPath $target -Recurse -Force -ErrorAction SilentlyContinue
    }
    New-Item -ItemType Directory -Path $target -Force | Out-Null

    & $Log "Extracting $name to $target..." 'INSTALL'
    Expand-Archive -LiteralPath $InstallerPath -DestinationPath $target -Force -ErrorAction Stop

    $exes = @(Get-ChildItem -LiteralPath $target -Filter *.exe -File -Recurse -ErrorAction SilentlyContinue)
    if ($exes.Count -eq 0) {
        & $Log "$name extracted to $target (no executable found)." 'SUCCESS'
        Start-Process "explorer.exe" $target
        return [pscustomobject]@{ Success = $true; Skipped = $false; ExitCode = 0; Message = "Extracted to $target." }
    }

    $is64 = [Environment]::Is64BitOperatingSystem
    $tokens = @($name -split '[^A-Za-z0-9]+' | Where-Object { $_.Length -ge 3 })
    $best = $null
    $bestScore = [int]::MinValue
    foreach ($exe in $exes) {
        $score = 0
        $base = $exe.BaseName
        foreach ($token in $tokens) {
            if ($base -like "*$token*") { $score += 3 }
        }
        if ($is64 -and $base -match '64') { $score += 2 }
        if (-not $is64 -and $base -notmatch '64') { $score += 1 }
        if ($base -match '(?i)setup|install') { $score -= 1 }
        if ($score -gt $bestScore) { $bestScore = $score; $best = $exe }
    }

    $args = [string]$App.Args
    if ($args) {
        $setup = $exes | Where-Object { $_.BaseName -match '(?i)setup|install' } |
                 Sort-Object Length -Descending | Select-Object -First 1
        if ($setup) { $best = $setup }
    }

    if ($best.BaseName -match '(?i)setup|install' -and $args) {
        & $Log "Running $($best.Name) $args..." 'INSTALL'
        $proc = Start-Process -FilePath $best.FullName -ArgumentList $args -PassThru -Wait
        if ($proc.ExitCode -ne 0 -and $proc.ExitCode -ne 3010 -and $proc.ExitCode -ne 1641) {
            throw "$name setup exited with code $($proc.ExitCode)."
        }
        & $Log "$name installed." 'SUCCESS'
        return [pscustomobject]@{ Success = $true; Skipped = $false; ExitCode = $proc.ExitCode; Message = 'Installed from archive.' }
    }

    & $Log "Launching $($best.FullName)..." 'INSTALL'
    if ($args) {
        Start-Process -FilePath $best.FullName -ArgumentList $args
    } else {
        Start-Process -FilePath $best.FullName
    }
    & $Log "$name launched from $target." 'SUCCESS'
    return [pscustomobject]@{ Success = $true; Skipped = $false; ExitCode = 0; Message = "Extracted to $target and launched." }
}

function Invoke-IsoInstall {
    param(
        [Parameter(Mandatory)] [object]$App,
        [Parameter(Mandatory)] [string]$InstallerPath,
        [scriptblock]$Log = { param($m, $l) Write-Host $m }
    )

    $name = [string]$App.Name
    $imagePath = (Resolve-Path -LiteralPath $InstallerPath).Path
    $mountedHere = $false
    $keepMounted = $false
    try {
        $image = Get-DiskImage -ImagePath $imagePath -ErrorAction SilentlyContinue
        if (-not $image -or -not $image.Attached) {
            & $Log "Mounting $name ISO..." 'INSTALL'
            $image = Mount-DiskImage -ImagePath $imagePath -StorageType ISO -PassThru -ErrorAction Stop
            $mountedHere = $true
        }

        $volume = $null
        for ($attempt = 0; $attempt -lt 30 -and -not $volume; $attempt++) {
            $volume = @(
                Get-DiskImage -ImagePath $imagePath -ErrorAction SilentlyContinue |
                Get-Disk -ErrorAction SilentlyContinue |
                Get-Partition -ErrorAction SilentlyContinue |
                Get-Volume -ErrorAction SilentlyContinue |
                Where-Object { $_.DriveLetter }
            ) | Select-Object -First 1
            if (-not $volume) {
                $volume = @(Get-Volume -ErrorAction SilentlyContinue |
                            Where-Object { $_.DriveType -eq 'CD-ROM' -and $_.DriveLetter }) |
                          Select-Object -First 1
            }
            if (-not $volume) { Start-Sleep -Milliseconds 500 }
        }
        if (-not $volume) { throw "$name ISO did not expose a drive letter." }

        $root = "$($volume.DriveLetter):\"
        & $Log "$name mounted at $root." 'INSTALL'

        $entry = [string]$App.IsoEntry
        if ([string]::IsNullOrWhiteSpace($entry)) {
            foreach ($candidate in @('AUTORUN.exe', 'setup.exe', 'Office\setup.exe', 'Office\deploy.exe')) {
                if (Test-Path -LiteralPath (Join-Path $root $candidate) -PathType Leaf) {
                    $entry = $candidate
                    break
                }
            }
        }
        if ([string]::IsNullOrWhiteSpace($entry)) {
            throw "No setup launcher was found on the $name ISO."
        }

        $launcher = Join-Path $root $entry
        if (-not (Test-Path -LiteralPath $launcher -PathType Leaf)) {
            throw "$entry was not found on the $name ISO."
        }

        $installArgs = [string]$App.Args
        if ($App.Wait -eq $false) {
            & $Log "Launching $name setup..." 'INSTALL'
            $keepMounted = $true
            if ($installArgs) { Start-Process -FilePath $launcher -ArgumentList $installArgs -WorkingDirectory $root }
            else { Start-Process -FilePath $launcher -WorkingDirectory $root }
            return [pscustomobject]@{ Success = $true; Skipped = $false; ExitCode = 0; Message = 'ISO setup launched.' }
        }

        & $Log "Installing $name from the mounted ISO..." 'INSTALL'
        if ($installArgs) {
            $proc = Start-Process -FilePath $launcher -ArgumentList $installArgs -WorkingDirectory $root -PassThru -Wait
        } else {
            $proc = Start-Process -FilePath $launcher -WorkingDirectory $root -PassThru -Wait
        }

        $code = $proc.ExitCode
        if ($code -ne 0 -and $code -ne 3010 -and $code -ne 1641) {
            throw "$name setup exited with code $code."
        }

        if ($App.Detect) {
            # The launcher can return before the vendor's setup engine has
            # finished copying files.  Wait for the installer processes to go
            # quiet, then verify the detected files.  Office's Click-to-Run
            # engine can hand off between setup.exe, deploy.exe and the
            # OfficeClickToRun service, so all of them count as busy.
            $setupNames = @('setup', 'deploy', 'helper', 'OfficeClickToRun', 'OfficeC2RClient', 'msiexec')
            $after = Get-AppInstallState -App $App
            $deadline = (Get-Date).AddMinutes(15)
            $quietSince = $null
            while (-not $after.Installed -and (Get-Date) -lt $deadline) {
                $busy = @(Get-Process -Name $setupNames -ErrorAction SilentlyContinue).Count -gt 0
                if ($busy) {
                    $quietSince = $null
                } elseif (-not $quietSince) {
                    $quietSince = Get-Date
                } elseif (((Get-Date) - $quietSince).TotalSeconds -ge 30) {
                    break
                }
                Start-Sleep -Seconds 2
                $after = Get-AppInstallState -App $App
            }
            if (-not $after.Installed) {
                # Never pull the source out from under a setup that is still
                # running; leave the image attached for the next check.
                if (@(Get-Process -Name $setupNames -ErrorAction SilentlyContinue).Count -gt 0) {
                    $keepMounted = $true
                    throw "$name setup is still running; the ISO was left mounted at $root."
                }
                throw "$name setup finished (exit $code) but the installed files were not found."
            }
            $version = if ($after.Version) { " $($after.Version)" } else { '' }
            & $Log "$name$version verified installed." 'SUCCESS'
        } else {
            & $Log "$name setup finished (exit $code)." 'SUCCESS'
        }

        return [pscustomobject]@{ Success = $true; Skipped = $false; ExitCode = $code; Message = 'Installed from ISO.' }
    } finally {
        if ($mountedHere -and -not $keepMounted) {
            try {
                Dismount-DiskImage -ImagePath $imagePath -ErrorAction Stop | Out-Null
                & $Log "$name ISO dismounted." 'INSTALL'
            } catch {
                & $Log "Could not dismount the $name ISO: $_" 'WARN'
            }
        }
    }
}

function Invoke-AppInstaller {
    param(
        [Parameter(Mandatory)] [object]$App,
        [string]$InstallerPath,
        [scriptblock]$Log = { param($m, $l) Write-Host $m },
        [switch]$Force,
        [switch]$Winget
    )

    $name = [string]$App.Name
    $type = [string]$App.Type
    if ($Winget -or $type -eq 'winget') {
        return (Invoke-WingetInstall -App $App -Log $Log -Force:$Force.IsPresent)
    }
    if ([string]::IsNullOrWhiteSpace($InstallerPath)) {
        throw "$name has no installer path."
    }

    $state = Get-AppInstallState -App $App

    if ($state.Installed -and -not $Force) {
        $version = if ($state.Version) { " $($state.Version)" } else { '' }
        & $Log "$name$version is already installed; skipping." 'SUCCESS'
        return [pscustomobject]@{ Success = $true; Skipped = $true; ExitCode = 0; Message = 'Already installed.' }
    }

    if ($App.Conflict) {
        $conflict = Test-AppConflict -App $App
        if ($conflict.Conflict) { throw $conflict.Message }
    }

    if ($App.Detect -and $state.RegistryHit -and -not $state.FileHit) {
        & $Log "$name looks half-installed; removing the broken entry first." 'WARN'
        Remove-BrokenAppInstall -App $App -Log $Log | Out-Null
    }

    foreach ($procName in @($App.StopProcesses)) {
        if ([string]::IsNullOrWhiteSpace([string]$procName)) { continue }
        Get-Process -Name ([string]$procName) -ErrorAction SilentlyContinue |
            Stop-Process -Force -ErrorAction SilentlyContinue
        & $Log "Stopped running $procName process(es) before installing $name." 'INSTALL'
    }

    $logPath = Join-Path $env:TEMP ("stc-{0}-install.log" -f ($name -replace '[^A-Za-z0-9]+', '-'))
    $installArgs = [string]$App.Args

    if ($type -eq 'zip') {
        return (Invoke-ArchiveInstall -App $App -InstallerPath $InstallerPath -Log $Log)
    }
    if ($type -eq 'msix') {
        return (Invoke-MsixInstall -App $App -InstallerPath $InstallerPath -Log $Log)
    }
    if ($type -eq 'iso') {
        return (Invoke-IsoInstall -App $App -InstallerPath $InstallerPath -Log $Log)
    }

    if ($type -eq 'msi') {
        if ($installArgs -notmatch '/l\*v') {
            $installArgs = "$installArgs /l*v `"$logPath`""
        }
        & $Log "Installing $name (MSI)..." 'INSTALL'
        $proc = Start-Process -FilePath 'msiexec.exe' -ArgumentList "/i `"$InstallerPath`" $installArgs" -PassThru -Wait
    } elseif ($App.Wait -eq $false) {
        # Portable tools (Rufus, GPU-Z, ...) have no silent installer.  Launch
        # them and return; the user drives the GUI.
        & $Log "Launching $name (portable tool)..." 'INSTALL'
        if ($installArgs) {
            Start-Process -FilePath $InstallerPath -ArgumentList $installArgs
        } else {
            Start-Process -FilePath $InstallerPath
        }
        & $Log "$name launched." 'SUCCESS'
        return [pscustomobject]@{ Success = $true; Skipped = $false; ExitCode = 0; Message = 'Launched portable tool.' }
    } else {
        & $Log "Installing $name..." 'INSTALL'
        if ($installArgs) {
            $proc = Start-Process -FilePath $InstallerPath -ArgumentList $installArgs -PassThru -Wait
        } else {
            $proc = Start-Process -FilePath $InstallerPath -PassThru -Wait
        }
    }

    $code = $proc.ExitCode

    # 0 = success, 3010 = reboot required, 1641 = reboot initiated.
    if ($code -ne 0 -and $code -ne 3010 -and $code -ne 1641) {
        throw "$name installer exited with code $code. Log: $logPath"
    }

    if ($App.Detect) {
        # Some installers return before the last registry write.  Re-check once
        # after a short delay, then fail loudly instead of claiming success.
        Start-Sleep -Seconds 1
        $after = Get-AppInstallState -App $App
        if (-not $after.Installed) {
            throw "$name reported success (exit $code) but is not installed. See $logPath"
        }
        $version = if ($after.Version) { " $($after.Version)" } else { '' }
        & $Log "$name$version verified installed." 'SUCCESS'
    } else {
        & $Log "$name installed (exit $code)." 'SUCCESS'
    }

    return [pscustomobject]@{ Success = $true; Skipped = $false; ExitCode = $code; Message = 'Installed.' }
}
