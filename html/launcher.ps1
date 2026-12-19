$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"

# LAN/Tailscale mirrors are direct; disable Windows proxy auto-discovery so
# WPAD cannot delay the first asset request.
[System.Net.WebRequest]::DefaultWebProxy = $null

# --- startup trace (STC_TRACE=0 disables; capped at 256 KB) ------------------
$script:LauncherTracePath = Join-Path (Join-Path $env:TEMP "stcwinutils") "trace.log"
$script:LauncherTraceEnabled = ($env:STC_TRACE -notmatch '^(0|false|no)$')
$script:LauncherClock = [System.Diagnostics.Stopwatch]::StartNew()
function Write-StcTrace {
    param([string]$Stage, [string]$Detail = '')
    if (-not $script:LauncherTraceEnabled) { return }
    $line = "{0:o} stage={1} ms={2} {3}`r`n" -f [DateTime]::UtcNow, $Stage, [int]$script:LauncherClock.ElapsedMilliseconds, $Detail
    try {
        if ((Test-Path -LiteralPath $script:LauncherTracePath) -and ((Get-Item -LiteralPath $script:LauncherTracePath).Length -gt 262144)) {
            Remove-Item -LiteralPath $script:LauncherTracePath -Force -ErrorAction SilentlyContinue
        }
        [System.IO.File]::AppendAllText($script:LauncherTracePath, $line)
    } catch { }
}
if ($script:LauncherTraceEnabled) {
    try { New-Item -ItemType Directory -Path (Split-Path -Parent $script:LauncherTracePath) -Force | Out-Null } catch { }
}

# The `win` bootstrap sets STC_BASE_URL before calling this script.  BaseUrl is
# the portless entrypoint on the ZimaOS gateway; FallbackBaseUrl is the direct
# nginx port, used when mDNS / the gateway is unavailable.  When the script is
# run from disk instead, fall back to the neighbouring settings.json.
$base = [string]$env:STC_BASE_URL
$fallbackBase = [string]$env:STC_FALLBACK_BASE_URL
if (-not $base -or -not $fallbackBase) {
    $settingsCandidates = @()
    if ($PSScriptRoot) { $settingsCandidates += (Join-Path $PSScriptRoot 'settings.json') }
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
# UAC elevation (ShellExecute runas) does not reliably inherit STC_BASE_URL.
# win writes bootstrap.json beside this script before the elevated relaunch, so
# recover the mirror there when settings.json is not downloaded yet.
if (-not $base -or -not $fallbackBase) {
    $bootstrapCandidates = @()
    if ($PSScriptRoot) { $bootstrapCandidates += (Join-Path $PSScriptRoot 'bootstrap.json') }
    $bootstrapCandidates += (Join-Path $env:TEMP 'stcwinutils\bootstrap.json')
    foreach ($candidate in ($bootstrapCandidates | Select-Object -Unique)) {
        if (-not (Test-Path -LiteralPath $candidate)) { continue }
        try {
            $bootstrap = Get-Content -LiteralPath $candidate -Raw | ConvertFrom-Json
            if (-not $base -and $bootstrap.Base) { $base = [string]$bootstrap.Base }
            if (-not $fallbackBase -and $bootstrap.Fallback) { $fallbackBase = [string]$bootstrap.Fallback }
            break
        } catch { }
    }
}
if (-not $base) {
    Write-Host "[ERROR] Deployment settings are missing. Run ./setup.sh on the server, then launch again." -ForegroundColor Red
    Write-Host "        Trace: $script:LauncherTracePath" -ForegroundColor DarkGray
    Read-Host "Press Enter to exit..."
    return
}
if (-not $fallbackBase) { $fallbackBase = $base }
$env:STC_BASE_URL = $base
$env:STC_FALLBACK_BASE_URL = $fallbackBase
Write-StcTrace 'launcher.entry' "base=$base fallback=$fallbackBase"

$dir  = Join-Path $env:TEMP "stcwinutils"
$statePath = Join-Path $dir "assets.state.json"

function Test-Admin {
    try {
        $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
        $principal = New-Object Security.Principal.WindowsPrincipal($identity)
        return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch {
        return $false
    }
}

# Silent installers need elevation. Re-run this one-liner elevated instead of
# letting every installer fail or pop its own UAC prompt.
$isAdmin = Test-Admin
Write-StcTrace 'launcher.admin' "elevated=$isAdmin"
if (-not $isAdmin) {
    Write-Host "[INFO] Requesting administrator rights..." -ForegroundColor Yellow

    # win writes the exact launcher body to %TEMP%; the elevated child runs it
    # as a file instead of downloading and parsing it again.
    $selfPath = [string]$env:STC_LAUNCHER_PATH
    if ($selfPath -and (Test-Path -LiteralPath $selfPath)) {
        Write-StcTrace 'launcher.relaunch' "file=$selfPath"
        Start-Process -FilePath "powershell.exe" -Verb RunAs -ArgumentList @(
            "-NoProfile",
            "-ExecutionPolicy", "Bypass",
            "-File", "`"$selfPath`""
        )
    } else {
        Write-StcTrace 'launcher.relaunch' 'uac-iwr'
        Start-Process -FilePath "powershell.exe" -Verb RunAs -ArgumentList @(
            "-NoProfile",
            "-ExecutionPolicy", "Bypass",
            "-Command", "`$env:STC_BASE_URL='$base'; `$env:STC_FALLBACK_BASE_URL='$fallbackBase'; [System.Net.WebRequest]::DefaultWebProxy=`$null; iwr -useb '$base/launcher.ps1' | iex"
        )
    }
    return
}

# Show the brand banner before the download chatter.  It is fetched directly
# (not from the asset cache) so it appears on the first launch too.  A missing
# banner must never delay or block the launcher.
$bannerText = $null
foreach ($bannerRoot in @($base, $fallbackBase) | Where-Object { $_ } | Select-Object -Unique) {
    try {
        $bannerResponse = Invoke-WebRequest -Uri "$bannerRoot/Assets/BANNER.txt" -UseBasicParsing -TimeoutSec 3 -ErrorAction Stop
        $bannerText = [string]$bannerResponse.Content
        if (-not [string]::IsNullOrWhiteSpace($bannerText)) { break }
    } catch { }
}
if ([string]::IsNullOrWhiteSpace($bannerText) -and $PSScriptRoot) {
    $localBannerPath = Join-Path $PSScriptRoot "Assets\BANNER.txt"
    if (Test-Path -LiteralPath $localBannerPath) {
        try { $bannerText = Get-Content -LiteralPath $localBannerPath -Raw } catch { }
    }
}
if (-not [string]::IsNullOrWhiteSpace($bannerText)) {
    Write-Host ""
    Write-Host $bannerText -ForegroundColor Green
}

Write-Host "[INFO] Preparing STC WinUtil..." -ForegroundColor Cyan
New-Item -ItemType Directory -Path $dir -Force | Out-Null

$files = @(
    "stcwinutils.ps1",
    "StcAppItem.dll",
    "inputXML.xaml",
    "applications.json",
    "tweaks.json",
    "tweak-presets.json",
    "packages.json",
    "settings.json",
    "modules\tweaks-engine.ps1",
    "modules\install-common.ps1",
    "Assets\icon.png"
)

$baseCandidates = @($base, $fallbackBase) | Where-Object { $_ } | Select-Object -Unique
Write-StcTrace 'launcher.assets' "count=$($files.Count) candidates=$($baseCandidates.Count)"

# ---------------------------------------------------------------------------
# Asset fetch: one round trip for the whole batch, then ETag validation.
# The extracted folder is the cache; assets.state.json stores the validators
# nginx sends so an unchanged file costs a 304 instead of ~300 KB.
# ---------------------------------------------------------------------------
Add-Type -AssemblyName System.Net.Http -ErrorAction SilentlyContinue

$state = @{}
if (Test-Path -LiteralPath $statePath) {
    try {
        $loadedState = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json
        foreach ($property in $loadedState.PSObject.Properties) {
            $state[$property.Name] = $property.Value
        }
    } catch { }
}

Write-StcTrace 'launcher.state' "entries=$($state.Count)"

$handler = New-Object System.Net.Http.HttpClientHandler
$handler.AutomaticDecompression = [System.Net.DecompressionMethods]::GZip -bor [System.Net.DecompressionMethods]::Deflate
$handler.UseProxy = $false
$client = New-Object System.Net.Http.HttpClient($handler)
$client.Timeout = [TimeSpan]::FromSeconds(5)

function New-AssetRequest {
    param(
        [Parameter(Mandatory)] $Client,
        [Parameter(Mandatory)] [hashtable]$State,
        [Parameter(Mandatory)] [string]$Root,
        [Parameter(Mandatory)] [string]$Relative,
        [Parameter(Mandatory)] [string]$Destination
    )

    $request = New-Object System.Net.Http.HttpRequestMessage([System.Net.Http.HttpMethod]::Get, "$Root/$Relative")
    $entry = $State[$Relative]
    if ($entry -and (Test-Path -LiteralPath $Destination)) {
        # Conditional GET: nginx answers 304 and the local copy stays valid.
        if ($entry.Etag) {
            [void]$request.Headers.TryAddWithoutValidation('If-None-Match', [string]$entry.Etag)
        } elseif ($entry.LastModified) {
            [void]$request.Headers.TryAddWithoutValidation('If-Modified-Since', [string]$entry.LastModified)
        }
    }

    $task = $Client.SendAsync($request)
    [pscustomobject]@{
        Relative    = $Relative
        Destination = $Destination
        Request     = $request
        Task        = $task
    }
}

$assets = @()
foreach ($file in $files) {
    $relative = $file -replace '\\', '/'
    $dest = Join-Path $dir $file
    $parent = Split-Path -Parent $dest
    if ($parent) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
    $assets += [pscustomobject]@{ Relative = $relative; Destination = $dest }
}

$pending = @($assets)
$served = @{}
$freshCount = 0
$notModifiedCount = 0
foreach ($root in $baseCandidates) {
    if ($pending.Count -eq 0) { break }

    $requests = @()
    foreach ($asset in $pending) {
        $requests += New-AssetRequest -Client $client -State $state -Root $root -Relative $asset.Relative -Destination $asset.Destination
    }

    try {
        [System.Threading.Tasks.Task]::WaitAll([System.Threading.Tasks.Task[]]@($requests.Task))
    } catch {
        # Aggregated failures are handled per request below.
    }

    $failed = @()
    foreach ($request in $requests) {
        $response = $null
        try {
            if ($request.Task.Status -ne [System.Threading.Tasks.TaskStatus]::RanToCompletion) {
                $failed += $request
                continue
            }

            $response = $request.Task.Result
            if ([int]$response.StatusCode -eq 304) {
                if (-not (Test-Path -LiteralPath $request.Destination)) {
                    $failed += $request
                } else {
                    $notModifiedCount++
                }
                continue
            }
            if (-not $response.IsSuccessStatusCode) {
                $failed += $request
                continue
            }

            $bytes = $response.Content.ReadAsByteArrayAsync().Result
            if (-not $bytes -or $bytes.Length -eq 0) {
                $failed += $request
                continue
            }

            $temp = "$($request.Destination).new"
            [System.IO.File]::WriteAllBytes($temp, $bytes)
            Move-Item -LiteralPath $temp -Destination $request.Destination -Force
            $served[$root] = 1 + [int]$served[$root]
            $freshCount++

            $etag = $null
            if ($response.Headers.ETag) { $etag = $response.Headers.ETag.ToString() }
            $lastModified = $null
            if ($response.Content.Headers.LastModified) {
                # PS unwraps Nullable<DateTimeOffset>; do not use .Value here.
                $lastModified = $response.Content.Headers.LastModified.ToString('R')
            }
            $state[$request.Relative] = [pscustomobject]@{
                Etag         = $etag
                LastModified = $lastModified
                Length       = $bytes.Length
            }
        } catch {
            $failed += $request
        } finally {
            if ($response) { $response.Dispose() }
            $request.Request.Dispose()
        }
    }

    $pending = $failed
}

$client.Dispose()

Write-StcTrace 'launcher.fetch' "fresh=$freshCount not-modified=$notModifiedCount pending=$($pending.Count)"

# Persist validators even after a partial failure so the next launch can 304.
try {
    $state | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $statePath -Encoding UTF8
} catch { }

if ($pending.Count -gt 0) {
    $unrecoverable = @()
    # Optional assets keep the UI usable when one download fails:
    # presets hide, and the row model falls back to the embedded C# compile.
    $optionalAssets = @('tweak-presets.json', 'StcAppItem.dll', 'Assets/icon.png')
    foreach ($request in $pending) {
        if (Test-Path -LiteralPath $request.Destination) {
            Write-Host "[WARN] Could not refresh $($request.Relative); using the cached copy." -ForegroundColor Yellow
        } elseif ($optionalAssets -contains $request.Relative) {
            Write-Host "[WARN] Optional asset $($request.Relative) is unavailable; using the built-in fallback." -ForegroundColor Yellow
        } else {
            $unrecoverable += $request.Relative
        }
    }
    if ($unrecoverable.Count -gt 0) {
        Write-Host "[ERROR] Failed to download: $($unrecoverable -join ', ')" -ForegroundColor Red
        Read-Host "Press Enter to exit..."
        return
    }
}

if ($served.Count -eq 0) {
    if ($pending.Count -gt 0) {
        Write-Host "[WARN] No repository mirror answered; running from the cached copy." -ForegroundColor Yellow
    }
} else {
    $bestRoot = ($served.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 1).Key
    if ($bestRoot -ne $base) {
        Write-Host "[WARN] $base is unavailable; using $bestRoot for this session." -ForegroundColor Yellow
        $env:STC_BASE_URL = $bestRoot
        $base = $bestRoot
    }
}

Write-Host "[INFO] Launching STC WinUtil UI..." -ForegroundColor Green
Write-StcTrace 'launcher.spawn'
try {
    Start-Process -FilePath "powershell.exe" -ArgumentList "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$dir\stcwinutils.ps1`"" -ErrorAction Stop
} catch {
    Write-StcTrace 'launcher.spawn.error' "$_"
    Write-Host "[ERROR] Could not start the UI: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host "        Trace: $script:LauncherTracePath" -ForegroundColor DarkGray
    Read-Host "Press Enter to exit..."
}
