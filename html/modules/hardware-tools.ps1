# STC WinUtil - hardware toolkit catalog, cache and update helpers.
#
# Dot-source this file from the WPF client and from toolkit background workers.
# Tool definitions come from packages.json -> hardwareTools.  Nothing here
# touches WPF controls; workers only write plain result objects into a
# synchronized hashtable.

function Get-StcToolCacheRoot {
    param([string]$Root)

    if (-not [string]::IsNullOrWhiteSpace($Root)) { return $Root }
    $base = [string]$env:LOCALAPPDATA
    if ([string]::IsNullOrWhiteSpace($base)) {
        $base = [Environment]::GetFolderPath('LocalApplicationData')
    }
    if ([string]::IsNullOrWhiteSpace($base)) { $base = [string]$env:TEMP }
    return (Join-Path $base 'STCWinUtil\tools')
}

function ConvertTo-StcToolSafeName {
    param([string]$Value)

    if ([string]::IsNullOrWhiteSpace($Value)) { return 'tool' }
    return ($Value -replace '[^A-Za-z0-9_.-]', '_')
}

function Get-StcHardwareToolCatalog {
    param([object]$Packages)

    if (-not $Packages) { return @() }
    $property = $Packages.PSObject.Properties['hardwareTools']
    if (-not $property -or -not $property.Value) { return @() }

    $items = New-Object System.Collections.ArrayList
    foreach ($raw in @($property.Value)) {
        if (-not $raw) { continue }
        $name = [string]$raw.Name
        $id = [string]$raw.Id
        if ([string]::IsNullOrWhiteSpace($id)) { $id = $name }
        $id = ConvertTo-StcToolSafeName $id
        if ([string]::IsNullOrWhiteSpace($name)) { $name = $id }

        $launchFile = [string]$raw.LaunchFile
        if (-not $launchFile) { $launchFile = [string]$raw.File }
        if (-not $launchFile) { $launchFile = "$id.exe" }

        $archive = ($raw.Archive -eq $true)
        $cacheFile = [string]$raw.CacheFile
        if (-not $cacheFile) {
            if ($archive) {
                try { $cacheFile = [System.IO.Path]::GetFileName(([Uri]([string]$raw.Url)).AbsolutePath) } catch { $cacheFile = "$id.zip" }
                if (-not $cacheFile) { $cacheFile = "$id.zip" }
            } else {
                $cacheFile = $launchFile
            }
        }

        $verifySignature = $true
        if ($raw.PSObject.Properties['VerifySignature'] -and $raw.VerifySignature -eq $false) {
            $verifySignature = $false
        }
        $cache = $true
        if ($raw.PSObject.Properties['Cache'] -and $raw.Cache -eq $false) {
            $cache = $false
        }

        $entry = [pscustomobject]@{
            Id              = $id
            Name            = $name
            Description     = [string]$raw.Description
            Homepage        = [string]$raw.Homepage
            Version         = [string]$raw.Version
            Url             = [string]$raw.Url
            HttpPath        = [string]$raw.HttpPath
            Sha256          = ([string]$raw.Sha256).ToLowerInvariant()
            VerifySignature = $verifySignature
            Archive         = $archive
            Cache           = $cache
            CacheFile       = $cacheFile
            LaunchFile      = $launchFile
            ShareKey        = [string]$raw.ShareKey
            SubPath         = [string]$raw.SubPath
            File            = [string]$raw.File
            Glob            = [string]$raw.Glob
            Args            = [string]$raw.Args
            Action          = [string]$raw.Action
            Icon            = [string]$raw.Icon
        }
        [void]$items.Add($entry)
    }
    return @($items.ToArray())
}

function Get-StcHardwareToolPaths {
    param(
        [Parameter(Mandatory)] [object]$Tool,
        [string]$Root
    )

    $dir = Join-Path (Get-StcToolCacheRoot -Root $Root) $Tool.Id
    $cachePath = Join-Path $dir $Tool.CacheFile
    $launchPath = Join-Path $dir $Tool.LaunchFile
    $metaPath = Join-Path $dir 'metadata.json'
    $meta = $null
    if (Test-Path -LiteralPath $metaPath) {
        try { $meta = Get-Content -LiteralPath $metaPath -Raw | ConvertFrom-Json } catch { $meta = $null }
    }
    $cacheExists = Test-Path -LiteralPath $cachePath -PathType Leaf
    $launchExists = Test-Path -LiteralPath $launchPath -PathType Leaf
    return [pscustomobject]@{
        Dir          = $dir
        CachePath    = $cachePath
        LaunchPath   = $launchPath
        MetadataPath = $metaPath
        Metadata     = $meta
        CacheExists  = $cacheExists
        LaunchExists = $launchExists
    }
}

function Get-StcHardwareToolShareName {
    param(
        [Parameter(Mandatory)] [object]$Tool,
        [object]$Settings
    )

    $key = [string]$Tool.ShareKey
    if ([string]::IsNullOrWhiteSpace($key) -or -not $Settings) { return '' }
    if ($Settings -is [hashtable]) {
        if ($Settings.ContainsKey($key)) { return [string]$Settings[$key] }
        return ''
    }
    $prop = $Settings.PSObject.Properties[$key]
    if ($prop) { return [string]$prop.Value }
    return ''
}

function Get-StcToolFileVersion {
    param([string]$Path)

    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { return '' }
    try {
        $info = [System.Diagnostics.FileVersionInfo]::GetVersionInfo($Path)
        if ($info.ProductVersion) { return [string]$info.ProductVersion }
        if ($info.FileVersion) { return [string]$info.FileVersion }
    } catch { }
    return ''
}

function Get-StcHardwareToolStatusText {
    param(
        [Parameter(Mandatory)] [object]$Tool,
        [string]$Root
    )

    $paths = Get-StcHardwareToolPaths -Tool $Tool -Root $Root
    if ($paths.LaunchExists) {
        $version = ''
        if ($paths.Metadata -and $paths.Metadata.Version) { $version = [string]$paths.Metadata.Version }
        if (-not $version) { $version = Get-StcToolFileVersion -Path $paths.LaunchPath }
        if ($version) { return "Cached v$version" }
        return 'Cached'
    }
    if ($Tool.Archive -and $paths.CacheExists) { return 'Archive cached; extract needed' }
    if ($Tool.ShareKey -and ($Tool.File -or $Tool.Glob)) { return 'Available via share' }
    if ($Tool.Url -or $Tool.HttpPath) { return 'Not cached' }
    return 'Unavailable'
}

function Get-StcToolSourceCandidates {
    param(
        [Parameter(Mandatory)] [object]$Tool,
        [string]$BaseUrl,
        [string]$FallbackBaseUrl
    )

    $urls = New-Object System.Collections.ArrayList
    if (-not [string]::IsNullOrWhiteSpace($Tool.HttpPath)) {
        $path = ([string]$Tool.HttpPath).TrimStart('/')
        if (-not [string]::IsNullOrWhiteSpace($BaseUrl)) {
            $url = $BaseUrl.TrimEnd('/') + '/' + $path
            if (-not $urls.Contains($url)) { [void]$urls.Add($url) }
        }
        if (-not [string]::IsNullOrWhiteSpace($FallbackBaseUrl)) {
            $url = $FallbackBaseUrl.TrimEnd('/') + '/' + $path
            if (-not $urls.Contains($url)) { [void]$urls.Add($url) }
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($Tool.Url)) {
        $url = [string]$Tool.Url
        if (-not $urls.Contains($url)) { [void]$urls.Add($url) }
    }
    return @($urls.ToArray())
}

function Get-StcToolRemoteMetadata {
    param(
        [Parameter(Mandatory)] [string]$Url,
        [int]$TimeoutMs = 8000
    )

    $lastError = 'request failed'
    foreach ($method in @('HEAD', 'GET')) {
        $request = $null
        $response = $null
        try {
            $request = [System.Net.HttpWebRequest]::Create($Url)
            $request.Method = $method
            $request.Timeout = $TimeoutMs
            $request.ReadWriteTimeout = $TimeoutMs
            $request.AllowAutoRedirect = $true
            $request.UserAgent = 'STCWinUtil/1.0'
            $response = $request.GetResponse()
            $length = [long]$response.ContentLength
            if ($length -lt 0) { $length = 0 }
            return [pscustomobject]@{
                Url          = $Url
                Status       = [int]$response.StatusCode
                Length       = $length
                LastModified = [string]$response.Headers['Last-Modified']
                ETag         = [string]$response.Headers['ETag']
            }
        } catch {
            $lastError = "$_"
        } finally {
            if ($response) { try { $response.Close() } catch { } }
        }
    }
    throw $lastError
}

function Invoke-StcHardwareToolCheck {
    param(
        [Parameter(Mandatory)] [object]$Tool,
        [string]$BaseUrl,
        [string]$FallbackBaseUrl,
        [string]$CacheRoot,
        [int]$TimeoutMs = 8000
    )

    $paths = Get-StcHardwareToolPaths -Tool $Tool -Root $CacheRoot
    $localHash = ''
    if ($paths.CacheExists) {
        try { $localHash = (Get-FileHash -LiteralPath $paths.CachePath -Algorithm SHA256).Hash.ToLowerInvariant() } catch { $localHash = '' }
    }
    $meta = $paths.Metadata
    $localVersion = ''
    if ($paths.LaunchExists) { $localVersion = Get-StcToolFileVersion -Path $paths.LaunchPath }
    if (-not $localVersion -and $meta -and $meta.Version) { $localVersion = [string]$meta.Version }
    if (-not $localVersion -and $Tool.Version) { $localVersion = [string]$Tool.Version }

    $candidates = @(Get-StcToolSourceCandidates -Tool $Tool -BaseUrl $BaseUrl -FallbackBaseUrl $FallbackBaseUrl)
    if ($candidates.Count -eq 0) {
        $shareOnly = [bool]($Tool.ShareKey -and ($Tool.File -or $Tool.Glob))
        return [pscustomobject]@{
            Id              = $Tool.Id
            State           = $(if ($shareOnly) { 'share' } else { 'nosource' })
            UpdateAvailable = $false
            Message         = $(if ($shareOnly) { 'Share-only tool (no update source)' } else { 'No source configured' })
            LocalExists     = $paths.LaunchExists
            LocalVersion    = $localVersion
            LocalHash       = $localHash
            Issues          = @()
            Offline         = $false
            SourceUrl       = ''
            CheckedAt       = (Get-Date).ToString('o')
        }
    }

    $issues = New-Object System.Collections.ArrayList
    if (-not $paths.LaunchExists -and -not $paths.CacheExists) { [void]$issues.Add('missing') }
    if ($Tool.Archive -and $paths.CacheExists -and -not $paths.LaunchExists) { [void]$issues.Add('needs-extract') }
    if ($paths.CacheExists -and $Tool.Sha256 -and $localHash -and $localHash -ne $Tool.Sha256) { [void]$issues.Add('hash-mismatch') }
    if ($paths.CacheExists -and $meta -and $meta.Sha256 -and $localHash -and $localHash -ne ([string]$meta.Sha256).ToLowerInvariant()) { [void]$issues.Add('cache-changed') }
    if ($meta -and $meta.Version -and $Tool.Version -and ([string]$meta.Version -ne $Tool.Version)) { [void]$issues.Add('catalog-version') }

    $remote = $null
    $sourceUrl = ''
    $remoteErrors = New-Object System.Collections.ArrayList
    foreach ($candidate in $candidates) {
        try {
            $remote = Get-StcToolRemoteMetadata -Url $candidate -TimeoutMs $TimeoutMs
            $sourceUrl = $candidate
            break
        } catch {
            [void]$remoteErrors.Add("$_")
        }
    }

    $offline = $false
    if (-not $remote) {
        $offline = $true
    } else {
        if ($meta -and $paths.CacheExists) {
            $remoteLength = 0
            if ($meta.PSObject.Properties['RemoteLength'] -and $meta.RemoteLength) { $remoteLength = [long]$meta.RemoteLength }
            if ($remoteLength -gt 0 -and $remote.Length -gt 0 -and $remoteLength -ne $remote.Length) {
                if (-not $issues.Contains('remote-changed')) { [void]$issues.Add('remote-changed') }
            }
            $remoteModified = ''
            if ($meta.PSObject.Properties['RemoteLastModified']) { $remoteModified = [string]$meta.RemoteLastModified }
            if ($remoteModified -and $remote.LastModified -and $remoteModified -ne $remote.LastModified) {
                if (-not $issues.Contains('remote-changed')) { [void]$issues.Add('remote-changed') }
            }
        }
    }

    $labels = @{
        'missing'         = 'not cached'
        'needs-extract'   = 'archive needs extraction'
        'hash-mismatch'   = 'catalog hash mismatch'
        'cache-changed'   = 'cached file changed'
        'catalog-version' = 'catalog version differs'
        'remote-changed'  = 'remote file changed'
    }

    if ($offline) {
        if (-not $paths.LaunchExists -and -not $paths.CacheExists) {
            $message = 'Offline; not cached'
        } elseif ($issues.Count -gt 0) {
            $parts = @()
            foreach ($issue in $issues) { $parts += $labels[[string]$issue] }
            $message = 'Offline; cached copy has: ' + ($parts -join ', ')
        } elseif ($localVersion) {
            $message = "Offline; cached v$localVersion ready"
        } else {
            $message = 'Offline; cached copy ready'
        }
        return [pscustomobject]@{
            Id              = $Tool.Id
            State           = 'offline'
            UpdateAvailable = $false
            Message         = $message
            LocalExists     = $paths.LaunchExists
            LocalVersion    = $localVersion
            LocalHash       = $localHash
            Issues          = @($issues.ToArray())
            Offline         = $true
            SourceUrl       = ''
            CheckedAt       = (Get-Date).ToString('o')
        }
    }

    $updateAvailable = ($issues.Count -gt 0)
    if ($updateAvailable) {
        $parts = @()
        foreach ($issue in $issues) { $parts += $labels[[string]$issue] }
        $message = 'Update available: ' + ($parts -join ', ')
        $state = 'update'
    } else {
        if ($localVersion) {
            $message = "Up to date v$localVersion"
        } else {
            $message = 'Up to date'
        }
        if ($localHash) { $message += ' (hash OK)' }
        $state = 'current'
    }

    return [pscustomobject]@{
        Id              = $Tool.Id
        State           = $state
        UpdateAvailable = $updateAvailable
        Message         = $message
        LocalExists     = $paths.LaunchExists
        LocalVersion    = $localVersion
        LocalHash       = $localHash
        Issues          = @($issues.ToArray())
        Offline         = $false
        SourceUrl       = $sourceUrl
        Remote          = $remote
        CheckedAt       = (Get-Date).ToString('o')
    }
}

function Invoke-StcHardwareToolUpdate {
    param(
        [Parameter(Mandatory)] [object]$Tool,
        [string]$BaseUrl,
        [string]$FallbackBaseUrl,
        [string]$CacheRoot,
        [scriptblock]$Progress
    )

    if (-not (Get-Command Invoke-StcDownload -ErrorAction SilentlyContinue)) {
        throw 'Installer helpers are not loaded (Invoke-StcDownload missing).'
    }

    $paths = Get-StcHardwareToolPaths -Tool $Tool -Root $CacheRoot
    $candidates = @(Get-StcToolSourceCandidates -Tool $Tool -BaseUrl $BaseUrl -FallbackBaseUrl $FallbackBaseUrl)
    if ($candidates.Count -eq 0) {
        throw "No download source configured for $($Tool.Name)."
    }
    if (-not (Test-Path -LiteralPath $paths.Dir)) {
        New-Item -ItemType Directory -Path $paths.Dir -Force | Out-Null
    }

    $stagePath = Join-Path $paths.Dir ($Tool.CacheFile + '.staging')
    $errors = New-Object System.Collections.ArrayList
    foreach ($uri in $candidates) {
        try {
            if (Test-Path -LiteralPath $stagePath) {
                Remove-Item -LiteralPath $stagePath -Force -ErrorAction SilentlyContinue
            }
            if ($Progress) {
                Invoke-StcDownload -Uri $uri -OutFile $stagePath -Progress $Progress | Out-Null
            } else {
                Invoke-StcDownload -Uri $uri -OutFile $stagePath | Out-Null
            }
            if (-not (Test-Path -LiteralPath $stagePath -PathType Leaf)) { throw 'Downloaded file is missing.' }
            $staged = Get-Item -LiteralPath $stagePath
            if ($staged.Length -lt 1) { throw 'Downloaded file is empty.' }

            $hash = (Get-FileHash -LiteralPath $stagePath -Algorithm SHA256).Hash.ToLowerInvariant()
            $verified = $false
            if ($Tool.Sha256 -and $hash -eq $Tool.Sha256) {
                $verified = $true
            }
            if (-not $verified -and $Tool.VerifySignature) {
                try {
                    $signature = Get-AuthenticodeSignature -LiteralPath $stagePath -ErrorAction Stop
                    if ($signature.Status -eq 'Valid') { $verified = $true }
                } catch { }
            }
            if (-not $verified) {
                throw 'Hash and signature verification failed.'
            }

            if ($Tool.Archive) {
                Move-Item -LiteralPath $stagePath -Destination $paths.CachePath -Force
                Expand-Archive -Path $paths.CachePath -DestinationPath $paths.Dir -Force -ErrorAction Stop
                if (-not (Test-Path -LiteralPath $paths.LaunchPath -PathType Leaf)) {
                    throw "Archive did not contain $($Tool.LaunchFile)."
                }
            } else {
                Move-Item -LiteralPath $stagePath -Destination $paths.CachePath -Force
                if (-not (Test-Path -LiteralPath $paths.LaunchPath -PathType Leaf)) {
                    throw "Downloaded file was not placed at $($Tool.LaunchFile)."
                }
            }

            $version = [string]$Tool.Version
            $detected = Get-StcToolFileVersion -Path $paths.LaunchPath
            if ($detected) { $version = $detected }
            $item = Get-Item -LiteralPath $paths.LaunchPath -ErrorAction Stop
            $stamp = (Get-Date).ToString('o')
            $meta = [ordered]@{
                Id                = $Tool.Id
                Version           = $version
                Sha256            = $hash
                Size              = [long]$item.Length
                CacheFile         = $Tool.CacheFile
                LaunchFile        = $Tool.LaunchFile
                Source            = $uri
                CheckedAt         = $stamp
                RemoteLength      = [long]$item.Length
                RemoteLastModified = ''
            }
            $json = $meta | ConvertTo-Json
            [System.IO.File]::WriteAllText($paths.MetadataPath, $json, (New-Object System.Text.UTF8Encoding($false)))

            return [pscustomobject]@{
                Success   = $true
                Id        = $Tool.Id
                Version   = $version
                Sha256    = $hash
                Source    = $uri
                Message   = "Updated $($Tool.Name) to v$version"
                CheckedAt = $stamp
            }
        } catch {
            [void]$errors.Add("$uri -> $_")
            if (Test-Path -LiteralPath $stagePath) {
                Remove-Item -LiteralPath $stagePath -Force -ErrorAction SilentlyContinue
            }
        }
    }

    # A previously downloaded archive may still be usable offline.
    if ($Tool.Archive -and (Test-Path -LiteralPath $paths.CachePath -PathType Leaf) -and -not (Test-Path -LiteralPath $paths.LaunchPath -PathType Leaf)) {
        try {
            Expand-Archive -Path $paths.CachePath -DestinationPath $paths.Dir -Force -ErrorAction Stop
            if (Test-Path -LiteralPath $paths.LaunchPath -PathType Leaf) {
                return [pscustomobject]@{
                    Success   = $true
                    Id        = $Tool.Id
                    Version   = [string]$Tool.Version
                    Sha256    = (Get-FileHash -LiteralPath $paths.CachePath -Algorithm SHA256).Hash.ToLowerInvariant()
                    Source    = 'local-cache'
                    Message   = "Extracted cached $($Tool.Name)"
                    CheckedAt = (Get-Date).ToString('o')
                }
            }
        } catch { }
    }

    throw ("Update failed for $($Tool.Name): " + ($errors -join ' | '))
}
