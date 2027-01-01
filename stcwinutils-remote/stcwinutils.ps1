<#
.SYNOPSIS
    STC WinUtil - Local CTT-style Repair Suite & Installer
.DESCRIPTION
    A modular, WPF-based Windows utility built according to CTT WinUtil architecture.
    Supports a local master repository (UNC/local) and a remote HTTP repository.
#>

# --- startup trace (STC_TRACE=0 disables; capped at 256 KB) ------------------
$script:TracePath = Join-Path (Join-Path $env:TEMP "stcwinutils") "trace.log"
$script:TraceEnabled = ($env:STC_TRACE -notmatch '^(0|false|no)$')
try {
    $script:ProcStartUtc = [System.Diagnostics.Process]::GetCurrentProcess().StartTime.ToUniversalTime()
} catch {
    $script:ProcStartUtc = [DateTime]::UtcNow
}
function Write-StcTrace {
    param([string]$Stage, [string]$Detail = '')
    if (-not $script:TraceEnabled) { return }
    $ms = ([DateTime]::UtcNow - $script:ProcStartUtc).TotalMilliseconds
    $line = "{0:o} stage={1} ms={2} {3}`r`n" -f [DateTime]::UtcNow, $Stage, [int]$ms, $Detail
    try {
        if ((Test-Path -LiteralPath $script:TracePath) -and ((Get-Item -LiteralPath $script:TracePath).Length -gt 262144)) {
            Remove-Item -LiteralPath $script:TracePath -Force -ErrorAction SilentlyContinue
        }
        [System.IO.File]::AppendAllText($script:TracePath, $line)
    } catch { }
}
if ($script:TraceEnabled) {
    try { New-Item -ItemType Directory -Path (Split-Path -Parent $script:TracePath) -Force | Out-Null } catch { }
}
Write-StcTrace 'ui.entry' "ps=$($PSVersionTable.PSVersion) cores=$([Environment]::ProcessorCount) os=$([Environment]::OSVersion.Version)"

Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName WindowsBase
Write-StcTrace 'ui.assemblies'

# Never die invisibly: the launcher starts this script with -WindowStyle Hidden.
trap {
    $fatalMessage = "STC WinUtil could not start.`n`n$($_.Exception.Message)"
    try { Write-StcTrace 'ui.fatal' "$($_.Exception.Message)" } catch { }
    try { [System.Windows.MessageBox]::Show($fatalMessage, "STC WinUtil", "OK", "Error") | Out-Null } catch { }
    exit 1
}

$ProgressPreference = 'SilentlyContinue'

# This tool talks to the LAN/Tailscale mirror directly; disable Windows proxy
# auto-discovery so the first request is not delayed by WPAD.
[System.Net.WebRequest]::DefaultWebProxy = $null

$script:ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Definition
if (-not $script:ScriptDir) {
    $script:ScriptDir = "$PSScriptRoot"
}

# Per-deployment settings.  html/ and stcwinutils-remote/ each carry their own
# generated settings.json; no host-specific defaults live in this script.
# BaseUrl is the entrypoint selected by the bootstrap (gateway or direct port);
# FallbackBaseUrl is the other mirror used when the first one is unavailable.
$script:Settings = @{
    BaseUrl         = ''
    FallbackBaseUrl = ''
    SmbHost         = ''
    SmbHostAlt      = ''
    SmbHostName     = ''
    SmbUser         = ''
    SoftwareShare   = ''
    MacShare        = ''
    BackupShare     = ''
    TestingShare    = ''
    TestingSubPath  = ''
    GamesShare      = ''
    SambaUser       = ''
    CacheProfile    = ''
    UserAgent       = 'STCWinUtil/1.0'
}
$settingsPath = Join-Path $script:ScriptDir 'settings.json'
if (Test-Path -LiteralPath $settingsPath) {
    try {
        $loadedSettings = Get-Content -LiteralPath $settingsPath -Raw | ConvertFrom-Json
        foreach ($prop in $loadedSettings.PSObject.Properties) {
            $script:Settings[$prop.Name] = $prop.Value
        }
    } catch {
        Write-Warning "Could not read settings.json: $_"
    }
}
# UAC elevation (ShellExecute runas) does not reliably inherit STC_BASE_URL.
# win writes bootstrap.json beside the launcher before elevation; use it when
# settings.json was not downloaded yet.
if (-not $script:Settings.BaseUrl -and $env:STC_BASE_URL) {
    $script:Settings.BaseUrl = [string]$env:STC_BASE_URL
}
if (-not $script:Settings.FallbackBaseUrl -and $env:STC_FALLBACK_BASE_URL) {
    $script:Settings.FallbackBaseUrl = [string]$env:STC_FALLBACK_BASE_URL
}
if (-not $script:Settings.BaseUrl) {
    $bootstrapPath = Join-Path $script:ScriptDir 'bootstrap.json'
    if (Test-Path -LiteralPath $bootstrapPath) {
        try {
            $bootstrap = Get-Content -LiteralPath $bootstrapPath -Raw | ConvertFrom-Json
            if ($bootstrap.Base) { $script:Settings.BaseUrl = [string]$bootstrap.Base }
            if ($bootstrap.Fallback) { $script:Settings.FallbackBaseUrl = [string]$bootstrap.Fallback }
        } catch { }
    }
}
if (-not $script:Settings.BaseUrl) {
    throw "Deployment settings are missing. Run ./setup.sh on the server, then launch again."
}
Write-StcTrace 'ui.settings' "base=$($script:Settings.BaseUrl) fallback=$($script:Settings.FallbackBaseUrl)"

# The bootstrap already probed which mirror is reachable; keep that choice even
# when settings.json names a host this client cannot resolve (e.g. LAN name
# over Tailscale/VPN).
if ($env:STC_BASE_URL) { $script:Settings.BaseUrl = [string]$env:STC_BASE_URL }
if ($env:STC_FALLBACK_BASE_URL) { $script:Settings.FallbackBaseUrl = [string]$env:STC_FALLBACK_BASE_URL }

# HTTP repository (served by stcwinutils-nginx)
$script:BaseUrl = [string]$script:Settings.BaseUrl
$script:FallbackBaseUrl = [string]$script:Settings.FallbackBaseUrl
if (-not $script:FallbackBaseUrl) { $script:FallbackBaseUrl = $script:BaseUrl }
$script:RemoteRepo = "$($script:BaseUrl)/tools/Apps"
$script:FallbackRemoteRepo = "$($script:FallbackBaseUrl)/tools/Apps"

# Installers are downloaded from the nginx repository at /tools/Apps.  The
# old local SMB repository (the tools share) is intentionally gone.

# Shared tweak logic used by both the WPF UI and the console modules.
$script:TweaksEnginePath = Join-Path $script:ScriptDir "modules\tweaks-engine.ps1"
if (Test-Path -LiteralPath $script:TweaksEnginePath) {
    . $script:TweaksEnginePath
} else {
    [System.Windows.MessageBox]::Show("Tweaks engine not found at $script:TweaksEnginePath", "STC WinUtil", "OK", "Error") | Out-Null
    exit
}

# Shared installer verification helpers (used by the background runspace).
$script:InstallCommonPath = Join-Path $script:ScriptDir "modules\install-common.ps1"
if (Test-Path -LiteralPath $script:InstallCommonPath) {
    . $script:InstallCommonPath
} else {
    [System.Windows.MessageBox]::Show("Installer helpers not found at $script:InstallCommonPath", "STC WinUtil", "OK", "Error") | Out-Null
    exit
}

$script:HardwareToolsPath = Join-Path $script:ScriptDir "modules\hardware-tools.ps1"
if (Test-Path -LiteralPath $script:HardwareToolsPath) {
    . $script:HardwareToolsPath
} else {
    [System.Windows.MessageBox]::Show("Hardware toolkit helpers not found at $script:HardwareToolsPath", "STC WinUtil", "OK", "Error") | Out-Null
    exit
}

$script:QuickCheckupPath = Join-Path $script:ScriptDir "modules\quick-checkup.ps1"
if (Test-Path -LiteralPath $script:QuickCheckupPath) {
    . $script:QuickCheckupPath
} else {
    [System.Windows.MessageBox]::Show("Quick Check Up collector not found at $script:QuickCheckupPath", "STC WinUtil", "OK", "Error") | Out-Null
    exit
}

$xamlPath = Join-Path $script:ScriptDir "inputXML.xaml"
if (-not (Test-Path $xamlPath)) {
    throw "XAML file not found at $xamlPath"
}

[xml]$xaml = Get-Content $xamlPath -Raw
$reader = New-Object System.Xml.XmlNodeReader $xaml
try {
    $window = [Windows.Markup.XamlReader]::Load($reader)
} catch {
    throw "Failed to parse XAML: $_"
}
Write-StcTrace 'ui.xaml'

# The XAML is loaded from a stream, so a relative Image Source cannot resolve.
# Load the downloaded logo explicitly and reuse it as the window icon too.
$imgLogo = $window.FindName("imgLogo")
$logoPath = Join-Path $script:ScriptDir "Assets\icon.png"
if ($imgLogo -and (Test-Path -LiteralPath $logoPath)) {
    try {
        $logoBitmap = New-Object System.Windows.Media.Imaging.BitmapImage
        $logoBitmap.BeginInit()
        $logoBitmap.CacheOption = [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad
        $logoBitmap.UriSource = New-Object System.Uri($logoPath)
        $logoBitmap.EndInit()
        $logoBitmap.Freeze()
        $imgLogo.Source = $logoBitmap
        $window.Icon = $logoBitmap
        Write-StcTrace 'ui.logo' "path=$logoPath"
    } catch {
        Write-StcTrace 'ui.logo.error' "$_"
    }
}

# Find UI Controls
$lstAppCategories = $window.FindName("lstAppCategories")
$lstApps = $window.FindName("lstApps")
$txtAppSearch = $window.FindName("txtAppSearch")
$lblAppCount = $window.FindName("lblAppCount")
$lblSelection = $window.FindName("lblSelection")
$lblDetailName = $window.FindName("lblDetailName")
$lblDetailMeta = $window.FindName("lblDetailMeta")
$lblDetailDescription = $window.FindName("lblDetailDescription")
$lblDetailSource = $window.FindName("lblDetailSource")
$lblDetailHomepage = $window.FindName("lblDetailHomepage")
$btnAppHomepage = $window.FindName("btnAppHomepage")
$btnClearSelection = $window.FindName("btnClearSelection")
$btnPresetBasic = $window.FindName("btnPresetBasic")
$btnPresetGaming = $window.FindName("btnPresetGaming")
$btnPresetCreator = $window.FindName("btnPresetCreator")
$pnlTweaks = $window.FindName("pnlTweaks")
$pnlTweakPresets = $window.FindName("pnlTweakPresets")
$lblTweakPresetStatus = $window.FindName("lblTweakPresetStatus")
$btnInstall = $window.FindName("btnInstall")
$btnApplyTweaks = $window.FindName("btnApplyTweaks")
$btnUndoTweaks = $window.FindName("btnUndoTweaks")
$chkRestorePoint = $window.FindName("chkRestorePoint")
$btnShareSoftware = $window.FindName("btnShareSoftware")
$btnShareBackups = $window.FindName("btnShareBackups")
$btnShareGames = $window.FindName("btnShareGames")
$btnShareTesting = $window.FindName("btnShareTesting")
$pnlHardwareTools = $window.FindName("pnlHardwareTools")
$lblToolkitStatus = $window.FindName("lblToolkitStatus")
$btnQuickCheckup = $window.FindName("btnQuickCheckup")
$lblQuickCheckStatus = $window.FindName("lblQuickCheckStatus")
$pbDownload = $window.FindName("pbDownload")
$lblProgress = $window.FindName("lblProgress")
$lblProgressDetail = $window.FindName("lblProgressDetail")
$lblHeaderStatus = $window.FindName("lblHeaderStatus")
$txtConsole = $window.FindName("txtConsole")
$btnLogToggle = $window.FindName("btnLogToggle")
$lblLogToggle = $window.FindName("lblLogToggle")
$lblSearchHint = $window.FindName("lblSearchHint")
$btnSearchClear = $window.FindName("btnSearchClear")
$pnlNotice = $window.FindName("pnlNotice")
$lblNotice = $window.FindName("lblNotice")
$pnlEmptyApps = $window.FindName("pnlEmptyApps")
$btnEmptyReset = $window.FindName("btnEmptyReset")
$lblDetailState = $window.FindName("lblDetailState")
$btnDetailSelect = $window.FindName("btnDetailSelect")

# ---------------------------------------------------------------------------
# Thread-safe logger: workers enqueue, the UI dispatcher timer drains & renders.
# This keeps the WPF window fully responsive during downloads/installations.
# ---------------------------------------------------------------------------
$script:LogQueue = New-Object System.Collections.Queue
$script:LogLock  = New-Object System.Object

# File log: the launcher runs the UI hidden, so without this a failed mount is
# invisible after the window closes. One file per day.
$script:LogDir = Join-Path $env:LOCALAPPDATA 'STCWinUtil\logs'
$script:LogFile = $null
try {
    New-Item -ItemType Directory -Path $script:LogDir -Force | Out-Null
    $script:LogFile = Join-Path $script:LogDir ("ui-{0}.log" -f (Get-Date -Format 'yyyyMMdd'))
} catch { }

$script:UiBusy = $false
$script:InstallPS = $null
$script:InstallHandle = $null
$script:InstallRunspace = $null
$script:InstallSync = $null
$script:LastProgressKey = ''
$script:SuppressSelectionUi = $false
$script:SelectionRefreshPending = $false
$script:UpdatingCategoryFilters = $false
$script:LogExpanded = $false
$script:DetectJob = $null
$script:AppTargetVersions = @{}
$script:ActiveSmbHost = $null
# One background SMB mount at a time; the worker cannot touch WPF objects.
$script:SmbJob = $null
$script:SmbButtons = @($btnShareSoftware, $btnShareBackups, $btnShareGames, $btnShareTesting)
$script:SmbWatchdogSeconds = 60
# Repair & Diagnostic Toolkit / Quick Check Up state.
$script:HardwareTools = @()
$script:HardwareState = @{}
$script:HardwareButtons = New-Object System.Collections.ArrayList
$script:HardwareJob = $null
$script:PendingToolCache = New-Object System.Collections.ArrayList
$script:QuickCheckJob = $null
$script:LastQuickCheck = $null
$script:SessionInstalledApps = New-Object System.Collections.ArrayList
$script:SessionTweaksApplied = New-Object System.Collections.ArrayList
$script:SessionTweaksReverted = New-Object System.Collections.ArrayList
$script:LastRestorePointStatus = 'Not requested'

# Live progress state shared with the background installer.  Workers only write
# plain values here; the UI timer renders them through the WPF dispatcher.
$script:ProgressState = [hashtable]::Synchronized(@{
    Percent       = 0
    Text          = 'Idle'
    Detail        = ''
    Indeterminate = $false
})

function Set-DownloadProgress {
    param(
        [int]$Percent = 0,
        [string]$Text = '',
        [bool]$Indeterminate = $false,
        [string]$Detail = ''
    )

    # $Window.Dispatcher.Invoke keeps the WPF controls owned by the UI thread,
    # so this is safe even when called from the log timer or a worker callback.
    $window.Dispatcher.Invoke([Action]{
        $pbDownload.IsIndeterminate = $Indeterminate
        if (-not $Indeterminate) {
            $pbDownload.Value = [Math]::Max(0, [Math]::Min(100, $Percent))
        }
        if ($Text) { $lblProgress.Text = $Text }
        if ($null -ne $Detail) { $lblProgressDetail.Text = $Detail }
    }, [System.Windows.Threading.DispatcherPriority]::Background) | Out-Null
}

function Write-Log {
    param([string]$Message, [string]$Level = "INFO")
    $line = "[$(Get-Date -Format 'HH:mm:ss')] [$Level] $Message"
    [System.Threading.Monitor]::Enter($script:LogLock)
    try {
        $script:LogQueue.Enqueue($line)
        if ($script:LogFile) {
            try {
                $fileLine = "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] [$Level] $Message"
                [System.IO.File]::AppendAllText($script:LogFile, $fileLine + "`r`n")
            } catch { }
        }
    } finally { [System.Threading.Monitor]::Exit($script:LogLock) }
}

function Write-StcError {
    param([string]$Context, [object]$ErrorObject)

    $detail = "Context=$Context"
    if ($ErrorObject -is [System.Management.Automation.ErrorRecord]) {
        $detail += " | Type=$($ErrorObject.Exception.GetType().FullName)"
        $detail += " | Message=$($ErrorObject.Exception.Message)"
        $detail += " | ScriptStack=$($ErrorObject.ScriptStackTrace -replace "`r?`n", ' <- ')"
        $detail += " | At=$($ErrorObject.InvocationInfo.PositionMessage -replace "`r?`n", ' ')"
    } elseif ($ErrorObject) {
        $detail += " | Detail=$ErrorObject"
    }
    $detail += " | PS=$($PSVersionTable.PSEdition) $($PSVersionTable.PSVersion)"
    $detail += " | Apartment=$([System.Threading.Thread]::CurrentThread.GetApartmentState())"
    $detail += " | OS=$([Environment]::OSVersion.VersionString)"
    Write-Log $detail "ERROR"
}

# Last-resort handlers. An exception escaping a WPF event handler otherwise
# kills the process with no visible error.
try {
    $window.Dispatcher.add_UnhandledException({
        param($sender, $e)
        try { Write-StcError "DispatcherUnhandledException" $e.Exception } catch { }
        try { $e.Handled = $true } catch { }
        try {
            [System.Windows.MessageBox]::Show("STC WinUtil hit an unexpected error and kept running.`n`n$($e.Exception.Message)", "STC WinUtil", "OK", "Warning") | Out-Null
        } catch { }
    })
} catch { }

try {
    [AppDomain]::CurrentDomain.add_UnhandledException({
        param($sender, $e)
        try { Write-StcError "AppDomainUnhandledException" $e.ExceptionObject } catch { }
    })
} catch { }

function Get-TrimmedConsoleText {
    param(
        [string]$Text,
        [int]$MaxChars = 50000,
        [int]$MaxLines = 500
    )

    if ([string]::IsNullOrEmpty($Text)) { return $Text }

    $lines = @($Text -split "`r?`n")
    if ($lines.Count -gt $MaxLines) {
        $lines = @($lines[($lines.Count - $MaxLines)..($lines.Count - 1)])
    }
    $trimmed = $lines -join "`r`n"
    if ($trimmed.Length -gt $MaxChars) {
        $trimmed = $trimmed.Substring($trimmed.Length - $MaxChars)
    }
    return $trimmed
}

function Add-ConsoleText {
    param([string]$Text)

    if ([string]::IsNullOrEmpty($Text)) { return }

    # Keep the log box bounded: installer output can otherwise grow without
    # limit and make the WPF text box slower with every batch.
    $txtConsole.AppendText($Text)
    if ($txtConsole.Text.Length -gt 50000) {
        $txtConsole.Text = Get-TrimmedConsoleText -Text $txtConsole.Text
    }
    $txtConsole.ScrollToEnd()
}

function Set-StcLogExpanded {
    param([bool]$Expanded)

    $script:LogExpanded = $Expanded
    $rootGrid = $window.Content
    if ($rootGrid -and $rootGrid.RowDefinitions.Count -gt 2) {
        if ($Expanded) {
            $rootGrid.RowDefinitions[2].Height = New-Object System.Windows.GridLength -ArgumentList 170
        } else {
            $rootGrid.RowDefinitions[2].Height = New-Object System.Windows.GridLength -ArgumentList 30
        }
    }
    if ($txtConsole) {
        if ($Expanded) {
            $txtConsole.Visibility = [System.Windows.Visibility]::Visible
        } else {
            $txtConsole.Visibility = [System.Windows.Visibility]::Collapsed
        }
    }
    if ($lblLogToggle) {
        if ($Expanded) { $lblLogToggle.Text = 'Hide' } else { $lblLogToggle.Text = 'Show' }
    }
}

$logTimer = New-Object System.Windows.Threading.DispatcherTimer
$logTimer.Interval = [TimeSpan]::FromMilliseconds(100)
$logTimer.Add_Tick({
    $batch = @()
    [System.Threading.Monitor]::Enter($script:LogLock)
    try {
        while ($script:LogQueue.Count -gt 0) { $batch += $script:LogQueue.Dequeue() }
    } finally {
        [System.Threading.Monitor]::Exit($script:LogLock)
    }

    if ($batch.Count -gt 0) {
        Add-ConsoleText (($batch -join "`r`n") + "`r`n")
    }

    # Render the latest worker progress.  Only touch WPF when something changed.
    if ($script:UiBusy -and $script:ProgressState) {
        $pct = [int]$script:ProgressState.Percent
        $text = [string]$script:ProgressState.Text
        $detail = [string]$script:ProgressState.Detail
        $ind = [bool]$script:ProgressState.Indeterminate
        $key = "$pct|$ind|$text|$detail"
        if ($key -ne $script:LastProgressKey) {
            $script:LastProgressKey = $key
            Set-DownloadProgress -Percent $pct -Text $text -Indeterminate $ind -Detail $detail
        }
    }

    if ($script:InstallSync) { Update-InstallRowState }
    if ($script:DetectJob) { Update-AppDetectionJob }

    if ($script:UiBusy -and $script:InstallHandle -and $script:InstallHandle.IsCompleted) {
        try {
            [void]$script:InstallPS.EndInvoke($script:InstallHandle)
        } catch {
            Add-ConsoleText "[ERROR] Background job error: $_`r`n"
        }
        try {
            $script:InstallPS.Dispose()
            $script:InstallRunspace.Dispose()
        } catch { }

        $script:InstallPS = $null
        $script:InstallHandle = $null
        $script:InstallRunspace = $null
        $finishedSync = $script:InstallSync
        $script:InstallSync = $null
        if ($finishedSync -and $finishedSync.InstalledNames) {
            foreach ($name in @($finishedSync.InstalledNames)) {
                $note = [string]$name
                if ($note -and -not $script:SessionInstalledApps.Contains($note)) {
                    [void]$script:SessionInstalledApps.Add($note)
                }
            }
        }
        $script:UiBusy = $false
        Update-InstallButton
        $btnApplyTweaks.IsEnabled = $true
        $window.Title = "STC WinUtil - Local Repair Suite"
        if ($lblHeaderStatus) { $lblHeaderStatus.Text = "READY" }

        # Leave the bar full for a moment, then reset it for the next batch.
        $script:ProgressState.Percent = 100
        $script:ProgressState.Text = 'Done'
        $script:ProgressState.Detail = ''
        $script:ProgressState.Indeterminate = $false
        Set-DownloadProgress -Percent 100 -Text 'Done' -Indeterminate $false
        $script:LastProgressKey = "100|False|Done|"
    }
})
$logTimer.Start()

# Brushes are created once and reused for every control (faster startup).
# Palette: Assets/Pallete.txt (canvas / surface / mint accent / muted text).
$brushConverter = New-Object System.Windows.Media.BrushConverter
$brushCanvas = $brushConverter.ConvertFromString("#FF0C0F11")
$brushPanel  = $brushConverter.ConvertFromString("#FF14191D")
$brushBorder = $brushConverter.ConvertFromString("#FF232A30")
$brushHeader = $brushConverter.ConvertFromString("#FF2CE0A6")
$brushText   = $brushConverter.ConvertFromString("#FFF4F6F8")
$brushMuted  = $brushConverter.ConvertFromString("#FF8B97A3")
$brushInput  = $brushConverter.ConvertFromString("#FF27313A")
$brushDanger = $brushConverter.ConvertFromString("#FFFF7B72")
$primaryButtonStyle = $window.FindResource("StcPrimaryButton")
$secondaryButtonStyle = $window.FindResource("StcSecondaryButton")

# Library row model.  A real .NET class gives WPF a stable two-way binding for
# the per-row checkbox (a PSCustomObject does not raise change notifications,
# and recycled virtualized rows would then show stale check states).
# The precompiled DLL loads in milliseconds; the embedded C# remains as a
# fallback so a missing download cannot break the UI.
$typeSource = 'compile'
if ('StcAppItem' -as [type]) {
    $typeSource = 'existing'
} else {
    $typeDllPath = Join-Path $script:ScriptDir 'StcAppItem.dll'
    if (Test-Path -LiteralPath $typeDllPath) {
        try {
            Add-Type -Path $typeDllPath
            $typeSource = 'dll'
        } catch {
            Write-Log "Could not load StcAppItem.dll: $_" "WARN"
        }
    }
}
if (-not ('StcAppItem' -as [type])) {
    Add-Type -TypeDefinition @"
public class StcAppItem : System.ComponentModel.INotifyPropertyChanged
{
    private bool _selected;
    private bool _installed;
    private string _installedVersion = "";
    private string _runState = "";
    private string _runKind = "";

    public string Key { get; set; }
    public string Name { get; set; }
    public string Category { get; set; }
    public string Description { get; set; }
    public string Homepage { get; set; }
    public string WingetId { get; set; }
    public string File { get; set; }
    public string Type { get; set; }
    public string Url { get; set; }
    public string Args { get; set; }
    public bool Cache { get; set; }
    public bool Wait { get; set; }
    public string SearchBlob { get; set; }

    public bool Selected
    {
        get { return _selected; }
        set
        {
            if (_selected == value) { return; }
            _selected = value;
            var handler = PropertyChanged;
            if (handler != null) { handler(this, new System.ComponentModel.PropertyChangedEventArgs("Selected")); }
        }
    }

    public string SourceLabel
    {
        get
        {
            if (Cache) { return "LOCAL"; }
            if (!string.IsNullOrEmpty(WingetId)) { return "WINGET"; }
            return "LINK";
        }
    }

    public string StatusLabel
    {
        get
        {
            if (Cache) { return "cached"; }
            if (!string.IsNullOrEmpty(WingetId)) { return "on demand"; }
            return "web";
        }
    }

    public string Subtitle
    {
        get
        {
            if (!string.IsNullOrEmpty(WingetId)) { return Category + " | " + WingetId; }
            if (!string.IsNullOrEmpty(Type)) { return Category + " | " + Type; }
            return Category;
        }
    }

    // Live install state.  The worker never touches this class: it writes
    // plain values into a synchronized map and the UI thread copies them in.
    public bool Installed
    {
        get { return _installed; }
        set
        {
            if (_installed == value) { return; }
            _installed = value;
            Raise("Installed");
            Raise("StateLabel");
            Raise("StateKind");
        }
    }

    public string InstalledVersion
    {
        get { return _installedVersion; }
        set
        {
            string next = value ?? "";
            if (_installedVersion == next) { return; }
            _installedVersion = next;
            Raise("InstalledVersion");
            Raise("StateLabel");
        }
    }

    public string RunState { get { return _runState; } }
    public string RunKind { get { return _runKind; } }

    public void SetRunState(string state, string kind)
    {
        string nextState = state ?? "";
        string nextKind = kind ?? "";
        if (_runState == nextState && _runKind == nextKind) { return; }
        _runState = nextState;
        _runKind = nextKind;
        Raise("RunState");
        Raise("RunKind");
        Raise("StateLabel");
        Raise("StateKind");
    }

    public string StateLabel
    {
        get
        {
            if (!string.IsNullOrEmpty(_runState)) { return _runState; }
            if (_installed)
            {
                if (!string.IsNullOrEmpty(_installedVersion)) { return "Installed " + _installedVersion; }
                return "Installed";
            }
            return "";
        }
    }

    public string StateKind
    {
        get
        {
            if (!string.IsNullOrEmpty(_runKind)) { return _runKind; }
            if (_installed) { return "installed"; }
            return "idle";
        }
    }

    private void Raise(string name)
    {
        var handler = PropertyChanged;
        if (handler != null) { handler(this, new System.ComponentModel.PropertyChangedEventArgs(name)); }
    }

    public event System.ComponentModel.PropertyChangedEventHandler PropertyChanged;
}
"@
}

Write-StcTrace 'ui.type' "source=$typeSource"

# Load and Parse JSON Data
$appsJsonPath = Join-Path $script:ScriptDir "applications.json"
$tweaksJsonPath = Join-Path $script:ScriptDir "tweaks.json"

$appsData = @{}
if (Test-Path $appsJsonPath) {
    $appsData = Get-Content $appsJsonPath -Raw | ConvertFrom-Json
}

$tweaksData = @()
if (Test-Path $tweaksJsonPath) {
    $tweaksData = Get-Content $tweaksJsonPath -Raw | ConvertFrom-Json
}

# Build the app library: a flat, searchable model plus a category index.
$script:AppItems = New-Object System.Collections.ArrayList
$script:AppRecords = @{}
$script:AppCategoryCounts = [ordered]@{}

foreach ($category in $appsData.psobject.properties.name) {
    $script:AppCategoryCounts[$category] = 0
    foreach ($app in $appsData.$category) {
        $key = "$category|$($app.Name)"
        $item = New-Object StcAppItem
        $item.Key = $key
        $item.Name = [string]$app.Name
        $item.Category = [string]$category
        $item.Description = [string]$app.Description
        $item.Homepage = [string]$app.Homepage
        $item.WingetId = [string]$app.WingetId
        $item.File = [string]$app.File
        $item.Type = [string]$app.Type
        $item.Url = [string]$app.Url
        $item.Args = [string]$app.Args
        $item.Cache = [bool]$app.Cache
        $item.Wait = $true
        if ($null -ne $app.Wait) { $item.Wait = [bool]$app.Wait }
        $item.SearchBlob = ("$($item.Name) $category $($item.WingetId) $($item.Description) $($item.Type)").ToLowerInvariant()

        # Optional target version for update detection.  Detect.MinVersion
        # counts too: it marks the oldest build the catalog entry accepts.
        $target = $null
        if ($app.TargetVersion) { $target = ConvertTo-StcVersion ([string]$app.TargetVersion) }
        if (-not $target -and $app.Detect -and $app.Detect.MinVersion) {
            $target = ConvertTo-StcVersion ([string]$app.Detect.MinVersion)
        }
        $script:AppTargetVersions[$key] = $target

        [void]$script:AppItems.Add($item)
        $script:AppRecords[$key] = $app
        $script:AppCategoryCounts[$category]++
    }
}

$script:AppCategoryNames = @('All')
foreach ($category in $script:AppCategoryCounts.Keys) {
    $script:AppCategoryNames += [string]$category
}

# Fast lookup tables used by the preset engine.
$script:AppItemByKey = @{}
$script:AppItemByName = @{}
foreach ($item in $script:AppItems) {
    $script:AppItemByKey[$item.Key] = $item
    $script:AppItemByName[$item.Name] = $item
}

# Curated packages from packages.json (local copy first, HTTP mirror second).
$packagesJsonPath = Join-Path $script:ScriptDir 'packages.json'
$packagesData = $null
if (Test-Path -LiteralPath $packagesJsonPath) {
    try {
        $packagesData = Get-Content -LiteralPath $packagesJsonPath -Raw | ConvertFrom-Json
    } catch {
        Write-Log "Could not parse packages.json: $_" "WARN"
    }
}
if (-not $packagesData -and $script:BaseUrl) {
    try {
        $packagesData = (Invoke-WebRequest -Uri "$($script:BaseUrl)/packages.json" -UseBasicParsing -ErrorAction Stop).Content |
                        ConvertFrom-Json
    } catch {
        Write-Log "Could not fetch packages.json from $($script:BaseUrl): $_" "WARN"
    }
}

$script:PresetLabels = [ordered]@{
    basic   = 'Basic'
    gaming  = 'Gaming'
    creator = 'Creator'
}
$script:Presets = @{}
foreach ($presetKey in $script:PresetLabels.Keys) {
    $names = @()
    if ($packagesData) {
        $property = $packagesData.PSObject.Properties[$presetKey]
        if ($property) { $names = @($property.Value) }
    }

    $presetItems = New-Object System.Collections.ArrayList
    foreach ($name in $names) {
        $appName = [string]$name
        if ([string]::IsNullOrWhiteSpace($appName)) { continue }
        $item = $script:AppItemByName[$appName]
        if (-not $item) {
            Write-Log "Preset '$($script:PresetLabels[$presetKey])' references unknown app '$appName'; skipped." "WARN"
            continue
        }
        if (-not $presetItems.Contains($item.Key)) { [void]$presetItems.Add($item.Key) }
    }
    $script:Presets[$presetKey] = $presetItems.ToArray()
}

$script:PresetButtons = @(
    @{ Key = 'basic';   Button = $btnPresetBasic },
    @{ Key = 'gaming';  Button = $btnPresetGaming },
    @{ Key = 'creator'; Button = $btnPresetCreator }
)
foreach ($entry in $script:PresetButtons) {
    if (-not $entry.Button) { continue }
    $count = @($script:Presets[$entry.Key]).Count
    $label = [string]$script:PresetLabels[$entry.Key]
    if ($count -gt 0) {
        $entry.Button.Content = "$label ($count)"
        $entry.Button.ToolTip = "Check the $count apps in the $label preset and show only them."
    } else {
        $entry.Button.IsEnabled = $false
        $entry.Button.ToolTip = "Preset '$label' is unavailable (packages.json missing or empty)."
    }
}

Write-StcTrace 'ui.json' "apps=$($script:AppItems.Count) tweaks=$(@($tweaksData).Count) presets=$($script:Presets.Count)"

$script:DetailHomepage = ''

function Update-SearchUi {
    if (-not $txtAppSearch) { return }
    $hasText = (-not [string]::IsNullOrEmpty($txtAppSearch.Text))
    if ($lblSearchHint) {
        if ($hasText) { $lblSearchHint.Visibility = [System.Windows.Visibility]::Collapsed }
        else { $lblSearchHint.Visibility = [System.Windows.Visibility]::Visible }
    }
    if ($btnSearchClear) {
        if ($hasText) { $btnSearchClear.Visibility = [System.Windows.Visibility]::Visible }
        else { $btnSearchClear.Visibility = [System.Windows.Visibility]::Collapsed }
    }
}

function Update-AppList {
    $selectedCategory = [string]$lstAppCategories.SelectedItem
    $category = 'All'
    if ($selectedCategory -match '^(.*) \(\d+\)$') {
        $category = $Matches[1]
    }
    if ($category -eq 'All apps') { $category = 'All' }
    $selectedOnly = ($category -eq 'Selected')
    $installedOnly = ($category -eq 'Installed')

    $term = ([string]$txtAppSearch.Text).Trim().ToLowerInvariant()
    $terms = @($term -split '\s+' | Where-Object { $_ })

    $filtered = New-Object System.Collections.ArrayList
    $installedShown = 0
    foreach ($item in $script:AppItems) {
        if ($selectedOnly) {
            if (-not $item.Selected) { continue }
        } elseif ($installedOnly) {
            if (-not $item.Installed) { continue }
        } elseif ($category -ne 'All' -and $item.Category -ne $category) {
            continue
        }
        $match = $true
        foreach ($word in $terms) {
            if (-not $item.SearchBlob.Contains($word)) { $match = $false; break }
        }
        if ($match) {
            [void]$filtered.Add($item)
            if ($item.Installed) { $installedShown++ }
        }
    }

    $previousSelection = $lstApps.SelectedItem
    $lstApps.ItemsSource = $filtered.ToArray()
    if ($previousSelection -and $filtered.Contains($previousSelection)) {
        $lstApps.SelectedItem = $previousSelection
    }
    Update-SearchUi
    if ($pnlEmptyApps) {
        if ($filtered.Count -eq 0) {
            $pnlEmptyApps.Visibility = [System.Windows.Visibility]::Visible
        } else {
            $pnlEmptyApps.Visibility = [System.Windows.Visibility]::Collapsed
        }
    }
    if ($selectedOnly) {
        $lblAppCount.Text = "{0} selected of {1} apps" -f $filtered.Count, $script:AppItems.Count
    } elseif ($installedOnly) {
        $lblAppCount.Text = "{0} installed of {1} apps" -f $filtered.Count, $script:AppItems.Count
    } else {
        $lblAppCount.Text = "{0} of {1} apps, {2} installed" -f $filtered.Count, $script:AppItems.Count, $installedShown
    }
    Update-AppSelectionSummary
}

function Get-StcAppActionKind {
    param([object]$Item)
    if (-not $Item) { return 'install' }
    if (-not $Item.Installed) { return 'install' }
    $target = $script:AppTargetVersions[$Item.Key]
    if (-not $target) { return 'skip' }
    $actual = ConvertTo-StcVersion ([string]$Item.InstalledVersion)
    if ($actual -and $actual -lt $target) { return 'update' }
    return 'skip'
}

function Show-AppDetails {
    $item = $lstApps.SelectedItem
    if (-not $item) {
        $lblDetailName.Text = "Select an app"
        $lblDetailMeta.Text = ""
        $lblDetailState.Text = ""
        $lblDetailDescription.Text = ""
        $lblDetailSource.Text = ""
        $lblDetailHomepage.Text = ""
        $btnAppHomepage.Visibility = "Collapsed"
        if ($btnDetailSelect) { $btnDetailSelect.Visibility = "Collapsed" }
        $script:DetailHomepage = ''
        return
    }

    $lblDetailName.Text = $item.Name
    $lblDetailMeta.Text = "$($item.Category)  |  $($item.SourceLabel)  |  $($item.StatusLabel)"

    $target = $script:AppTargetVersions[$item.Key]
    $action = Get-StcAppActionKind -Item $item
    if ($item.RunState) {
        $stateText = $item.RunState
    } elseif ($item.Installed) {
        $versionText = ''
        if ($item.InstalledVersion) { $versionText = " $($item.InstalledVersion)" }
        if ($action -eq 'update') {
            $stateText = "Installed$versionText - will update to $target"
        } elseif ($target) {
            $stateText = "Installed$versionText - up to date"
        } else {
            $stateText = "Installed$versionText"
        }
    } else {
        $stateText = "Not installed - will be installed"
    }
    if ($lblDetailState) { $lblDetailState.Text = $stateText }
    $lblDetailDescription.Text = $item.Description

    if ($item.Cache) {
        $lblDetailSource.Text = "Source: local NAS repository ($($item.File))"
    } elseif ($item.WingetId) {
        $lblDetailSource.Text = "Source: winget ($($item.WingetId))"
    } else {
        $lblDetailSource.Text = "Source: vendor download"
    }

    if ($btnDetailSelect) {
        $btnDetailSelect.Visibility = "Visible"
        if ($item.Selected) {
            $btnDetailSelect.Content = "Remove from Queue"
        } else {
            $btnDetailSelect.Content = "Add to Queue"
        }
    }

    $script:DetailHomepage = $item.Homepage
    if ($item.Homepage) {
        $lblDetailHomepage.Text = $item.Homepage
        $btnAppHomepage.Visibility = "Visible"
    } else {
        $lblDetailHomepage.Text = ""
        $btnAppHomepage.Visibility = "Collapsed"
    }
}

function Get-SelectedAppCount {
    return @($script:AppItems | Where-Object { $_.Selected }).Count
}

function Get-SelectedCategoryKey {
    if (-not $lstAppCategories.SelectedItem) { return 'All apps' }
    $text = [string]$lstAppCategories.SelectedItem
    if ($text -match '^(.*) \(\d+\)$') { return $Matches[1] }
    return $text
}

function Update-CategoryFilters {
    param([string]$SelectKey = '')

    $currentKey = $SelectKey
    if (-not $currentKey) { $currentKey = Get-SelectedCategoryKey }
    if (-not $currentKey) { $currentKey = 'All apps' }

    $selectedCount = Get-SelectedAppCount
    $installedCount = @($script:AppItems | Where-Object { $_.Installed }).Count
    $items = New-Object System.Collections.ArrayList
    [void]$items.Add("Selected ($selectedCount)")
    [void]$items.Add("Installed ($installedCount)")
    [void]$items.Add("All apps ($($script:AppItems.Count))")
    foreach ($category in $script:AppCategoryCounts.Keys) {
        [void]$items.Add("$category ($($script:AppCategoryCounts[$category]))")
    }

    # Rebuilding ItemsSource would normally fire SelectionChanged and refresh
    # the centre list; suppress that and let the caller refresh once instead.
    $script:UpdatingCategoryFilters = $true
    try {
        $lstAppCategories.ItemsSource = $items.ToArray()
        $target = 0
        for ($i = 0; $i -lt $items.Count; $i++) {
            if (([string]$items[$i]) -match '^(.*) \(\d+\)$' -and $Matches[1] -eq $currentKey) {
                $target = $i
                break
            }
        }
        $lstAppCategories.SelectedIndex = $target
    } finally {
        $script:UpdatingCategoryFilters = $false
    }
}

function Update-InstallButton {
    if (-not $btnInstall) { return }
    if ($script:UiBusy) {
        $btnInstall.IsEnabled = $false
        $btnInstall.Content = 'Installing...'
        return
    }
    $count = 0
    $updates = 0
    foreach ($item in $script:AppItems) {
        if (-not $item.Selected) { continue }
        $count++
        if ((Get-StcAppActionKind -Item $item) -eq 'update') { $updates++ }
    }
    if ($count -eq 0) {
        $btnInstall.IsEnabled = $false
        $btnInstall.Content = 'Install Selected Apps'
    } elseif ($updates -gt 0) {
        $btnInstall.IsEnabled = $true
        $btnInstall.Content = "Install $count App(s) ($updates update)"
    } else {
        $btnInstall.IsEnabled = $true
        $btnInstall.Content = "Install $count App(s)"
    }
}

function Update-AppSelectionSummary {
    $count = Get-SelectedAppCount
    $installedCount = @($script:AppItems | Where-Object { $_.Selected -and $_.Installed }).Count
    if ($count -eq 0) {
        $lblSelection.Text = "No apps selected"
    } elseif ($installedCount -gt 0) {
        $lblSelection.Text = "$count app(s) selected, $installedCount already installed"
    } else {
        $lblSelection.Text = "$count app(s) selected"
    }
    Update-InstallButton
}

function Refresh-SelectionUi {
    if ($script:SuppressSelectionUi) { return }
    Update-AppSelectionSummary
    Update-CategoryFilters
    if ((Get-SelectedCategoryKey) -eq 'Selected') {
        Update-AppList
    }
    if ($lstApps.SelectedItem) { Show-AppDetails }
}

function Queue-SelectionRefresh {
    if ($script:SuppressSelectionUi -or $script:SelectionRefreshPending) { return }
    $script:SelectionRefreshPending = $true
    $window.Dispatcher.BeginInvoke([Action]{
        $script:SelectionRefreshPending = $false
        Refresh-SelectionUi
    }, [System.Windows.Threading.DispatcherPriority]::Background) | Out-Null
}

function Clear-AppSelection {
    $script:SuppressSelectionUi = $true
    try {
        foreach ($item in $script:AppItems) { $item.Selected = $false }
    } finally {
        $script:SuppressSelectionUi = $false
    }
    Update-AppSelectionSummary
    Update-CategoryFilters
    if ((Get-SelectedCategoryKey) -eq 'Selected') { Update-AppList }
    if ($lstApps.SelectedItem) { Show-AppDetails }
}

function Apply-Preset {
    param([string]$Key)

    if (-not $script:Presets.ContainsKey($Key)) {
        Write-Log "Preset '$Key' is not defined in packages.json." "WARN"
        return
    }

    $presetKeys = @($script:Presets[$Key])
    $label = [string]$script:PresetLabels[$Key]
    if ($presetKeys.Count -eq 0) {
        Write-Log "Preset '$label' has no valid applications." "WARN"
        return
    }

    # Bulk changes must not queue one UI refresh per row.
    $script:SuppressSelectionUi = $true
    try {
        foreach ($item in $script:AppItems) { $item.Selected = $false }
        foreach ($itemKey in $presetKeys) {
            $selectedItem = $script:AppItemByKey[$itemKey]
            if ($selectedItem) { $selectedItem.Selected = $true }
        }
    } finally {
        $script:SuppressSelectionUi = $false
    }

    $count = Get-SelectedAppCount
    # Presets should show every queued app in one clean list, not the subset
    # left behind by an old search term.
    if ($txtAppSearch.Text) { $txtAppSearch.Text = '' }
    Update-AppSelectionSummary
    Update-CategoryFilters -SelectKey 'Selected'
    Update-AppList
    if ($lstApps.SelectedItem) { Show-AppDetails }
    Write-Log "Applied preset '$label' ($count apps selected)." "INFO"
}

# The item model raises Selected changes; coalesce them so a fast click burst
# only rebuilds the category counter and Selected view once.
$selectionChangedHandler = [System.ComponentModel.PropertyChangedEventHandler]{
    param($sender, $eventArgs)
    if ($eventArgs.PropertyName -ne 'Selected') { return }
    Queue-SelectionRefresh
}
foreach ($item in $script:AppItems) {
    $item.add_PropertyChanged($selectionChangedHandler)
}

$txtAppSearch.Add_TextChanged({ Update-SearchUi; Update-AppList })
$lstAppCategories.Add_SelectionChanged({
    if ($script:UpdatingCategoryFilters) { return }
    Update-AppList
})
$lstApps.Add_SelectionChanged({ Show-AppDetails })

$btnClearSelection.Add_Click({ Clear-AppSelection })
$btnPresetBasic.Add_Click({ Apply-Preset -Key 'basic' })
$btnPresetGaming.Add_Click({ Apply-Preset -Key 'gaming' })
$btnPresetCreator.Add_Click({ Apply-Preset -Key 'creator' })
$btnAppHomepage.Add_Click({
    if ($script:DetailHomepage) {
        try { Start-Process $script:DetailHomepage } catch { Write-Log "Could not open $($script:DetailHomepage): $_" "ERROR" }
    }
})
if ($btnDetailSelect) {
    $btnDetailSelect.Add_Click({
        $item = $lstApps.SelectedItem
        if (-not $item) { return }
        $item.Selected = -not $item.Selected
        Show-AppDetails
    })
}
if ($btnSearchClear) {
    $btnSearchClear.Add_Click({
        $txtAppSearch.Text = ''
        [void]$txtAppSearch.Focus()
    })
}
if ($btnEmptyReset) {
    $btnEmptyReset.Add_Click({
        if ($txtAppSearch.Text) { $txtAppSearch.Text = '' }
        Update-CategoryFilters -SelectKey 'All apps'
        Update-AppList
    })
}
if ($btnLogToggle) {
    $btnLogToggle.Add_Click({ Set-StcLogExpanded -Expanded (-not $script:LogExpanded) })
}
$window.Add_KeyDown({
    param($sender, $e)
    $ctrl = ([System.Windows.Input.Keyboard]::Modifiers -band [System.Windows.Input.ModifierKeys]::Control) -ne 0
    if ($ctrl -and $e.Key -eq [System.Windows.Input.Key]::F) {
        if ($txtAppSearch) {
            [void]$txtAppSearch.Focus()
            $txtAppSearch.SelectAll()
            $e.Handled = $true
        }
    } elseif ($ctrl -and $e.Key -eq [System.Windows.Input.Key]::L) {
        Set-StcLogExpanded -Expanded (-not $script:LogExpanded)
        $e.Handled = $true
    } elseif ($e.Key -eq [System.Windows.Input.Key]::Escape) {
        if ($txtAppSearch -and $txtAppSearch.IsKeyboardFocused -and $txtAppSearch.Text) {
            $txtAppSearch.Text = ''
            $e.Handled = $true
        }
    }
})

Update-CategoryFilters -SelectKey 'All apps'
Update-AppList
Write-StcTrace 'ui.list' "items=$($script:AppItems.Count)"

# Installed-app detection runs in the background; the UI timer copies the
# plain results into the row model once it finishes.
function Start-AppDetectionJob {
    $appsPayload = New-Object System.Collections.ArrayList
    foreach ($item in $script:AppItems) {
        $record = $script:AppRecords[$item.Key]
        if (-not $record) { continue }
        $detect = $null
        if ($record.Detect) { $detect = $record.Detect }
        [void]$appsPayload.Add([pscustomobject]@{ Key = $item.Key; Name = $item.Name; Detect = $detect })
    }
    if ($appsPayload.Count -eq 0) { return }

    $sync = [hashtable]::Synchronized(@{
        Apps               = $appsPayload.ToArray()
        InstallCommonPath  = $script:InstallCommonPath
        Results            = [hashtable]::Synchronized(@{})
        Done               = $false
    })

    $runspace = [runspacefactory]::CreateRunspace()
    $runspace.ApartmentState = "MTA"
    $runspace.ThreadOptions = "ReuseThread"
    $runspace.Open()
    $runspace.SessionStateProxy.SetVariable("sync", $sync)

    $ps = [powershell]::Create()
    $ps.Runspace = $runspace
    [void]$ps.AddScript({
        $ProgressPreference = 'SilentlyContinue'
        try { . $sync.InstallCommonPath } catch { }

        $index = Get-StcUninstallIndex
        foreach ($app in $sync.Apps) {
            $snap = Get-StcInstalledSnapshot -App $app -UninstallIndex $index
            $sync.Results[[string]$app.Key] = @{ Installed = [bool]$snap.Installed; Version = [string]$snap.Version }
        }
        $sync.Done = $true
    })

    $handle = $ps.BeginInvoke()
    $script:DetectJob = @{
        PS       = $ps
        Runspace = $runspace
        Handle   = $handle
        Sync     = $sync
        Started  = [DateTime]::UtcNow
    }
}

function Update-AppDetectionJob {
    $job = $script:DetectJob
    if (-not $job) { return }
    if (-not $job.Handle.IsCompleted) {
        $elapsed = ([DateTime]::UtcNow - $job.Started).TotalSeconds
        if ($elapsed -ge 120) {
            Write-Log "Installed-app detection timed out; continuing without it." "WARN"
            try { $job.PS.Dispose() } catch { }
            try { $job.Runspace.Dispose() } catch { }
            $script:DetectJob = $null
        }
        return
    }
    try { [void]$job.PS.EndInvoke($job.Handle) } catch {
        Write-Log "Installed-app detection failed: $_" "WARN"
    }
    try { $job.PS.Dispose() } catch { }
    try { $job.Runspace.Dispose() } catch { }
    $script:DetectJob = $null

    $changed = $false
    foreach ($key in @($job.Sync.Results.Keys)) {
        $item = $script:AppItemByKey[$key]
        if (-not $item) { continue }
        $info = $job.Sync.Results[$key]
        $wasInstalled = $item.Installed
        $item.Installed = [bool]$info.Installed
        if ($info.Version) { $item.InstalledVersion = [string]$info.Version }
        if ($item.Installed -ne $wasInstalled -or $info.Version) { $changed = $true }
    }
    if ($changed) {
        Update-CategoryFilters
        Update-AppList
        Update-AppSelectionSummary
        if ($lstApps.SelectedItem) { Show-AppDetails }
        Write-Log ("Installed-app detection finished: {0} application(s) found." -f (@($script:AppItems | Where-Object { $_.Installed }).Count)) "INFO"
    }
}

function Update-InstallRowState {
    $sync = $script:InstallSync
    if (-not $sync) { return }
    $rowState = $sync.RowState
    if (-not $rowState) { return }
    $changed = $false
    foreach ($key in @($rowState.Keys)) {
        $item = $script:AppItemByKey[$key]
        if (-not $item) { continue }
        $state = $rowState[$key]
        $label = [string]$state.Label
        $kind = [string]$state.Kind
        if ($item.RunState -ne $label -or $item.RunKind -ne $kind) {
            if ($kind -eq 'installed' -or $kind -eq 'done') {
                if (-not $item.Installed) { $item.Installed = $true }
            }
            $item.SetRunState($label, $kind)
            $changed = $true
        }
    }
    if ($changed) {
        if ($lstApps.SelectedItem) { Show-AppDetails }
        Update-InstallButton
    }
}

$window.Add_Loaded({
    Update-AppNotices
    Start-AppDetectionJob
})

# Tweaks are built on the first visit to the Windows Tweaks tab.  Creating 47
# WPF elements during startup delayed the first paint for a tab the user may
# never open, while the Installers tab is always the initial view.
$script:TweakCheckboxes = @()
$script:TweakById = @{}
$script:TweakPresetsByName = @{}
$script:TweaksInitialized = $false
$script:TweakPresetsLoaded = $false

# Presets live in tweak-presets.json so adding or reordering one is a data
# change.  They only toggle the existing checkboxes; nothing is applied until
# the user presses Apply Selected Tweaks.
function Initialize-TweakPresets {
    if ($script:TweakPresetsLoaded) { return }
    $script:TweakPresetsLoaded = $true

    if (-not $pnlTweakPresets) { return }

    $presetBrush = $brushConverter.ConvertFromString("#FF1B2228")
    $clearBorder = $brushConverter.ConvertFromString("#FF232A30")

    $presetList = @()
    $presetPath = Join-Path $script:ScriptDir "tweak-presets.json"
    if (-not (Test-Path -LiteralPath $presetPath)) {
        Write-Log "Tweak presets are unavailable: tweak-presets.json is missing." "WARN"
        if ($lblTweakPresetStatus) { $lblTweakPresetStatus.Text = "Presets unavailable (tweak-presets.json missing)." }
    } else {
        try {
            $presetDocument = Get-Content -LiteralPath $presetPath -Raw | ConvertFrom-Json
            $presetList = @($presetDocument.Presets)
        } catch {
            Write-Log "Could not read tweak-presets.json: $_" "WARN"
            if ($lblTweakPresetStatus) { $lblTweakPresetStatus.Text = "Presets unavailable (invalid tweak-presets.json)." }
        }
    }

    foreach ($preset in $presetList) {
        $presetName = [string]$preset.Name
        $presetIds = @($preset.Tweaks | Where-Object { $_ } | Select-Object -Unique)
        if (-not $presetName -or $presetIds.Count -eq 0) {
            Write-Log "Tweak preset '$presetName' has no tweaks; skipped." "WARN"
            continue
        }
        if ($script:TweakPresetsByName.ContainsKey($presetName)) {
            Write-Log "Tweak preset '$presetName' is defined more than once; keeping the first." "WARN"
            continue
        }

        $script:TweakPresetsByName[$presetName] = [pscustomobject]@{
            Name        = $presetName
            Description = [string]$preset.Description
            Tweaks      = $presetIds
        }

        $button = New-Object System.Windows.Controls.Button
        $button.Content = $presetName
        $button.Tag = $presetName
        $button.Height = 32
        $button.MinWidth = 96
        $button.Margin = "0,0,8,0"
        $button.Padding = "10,4"
        $button.FontSize = 13
        if ($secondaryButtonStyle) { $button.Style = $secondaryButtonStyle }
        $button.Background = $presetBrush
        $button.Foreground = $brushText
        $button.BorderBrush = $brushHeader
        $button.BorderThickness = "1"
        if ($preset.Description) { $button.ToolTip = [string]$preset.Description }
        $button.Add_Click({
            param($sender, $eventArgs)
            $senderTag = if ($sender) { $sender.Tag } else { $this.Tag }
            Apply-TweakPreset -Name ([string]$senderTag)
        })
        $pnlTweakPresets.Children.Add($button) | Out-Null
    }

    # Clear stays available even when the preset file is missing or invalid, so
    # the user can always reset the tweak checkboxes.
    $clearButton = New-Object System.Windows.Controls.Button
    $clearButton.Content = "Clear"
    $clearButton.Height = 32
    $clearButton.MinWidth = 80
    $clearButton.Margin = "0,0,8,0"
    $clearButton.Padding = "10,4"
    $clearButton.FontSize = 13
    if ($secondaryButtonStyle) { $clearButton.Style = $secondaryButtonStyle }
    $clearButton.Background = $presetBrush
    $clearButton.Foreground = $brushText
    $clearButton.BorderBrush = $clearBorder
    $clearButton.BorderThickness = "1"
    $clearButton.ToolTip = "Uncheck every tweak. Does not change the restore-point option."
    $clearButton.Add_Click({ Clear-TweakSelection })
    $pnlTweakPresets.Children.Add($clearButton) | Out-Null
}

function Apply-TweakPreset {
    param(
        [Parameter(Mandatory)]
        [string]$Name
    )

    Initialize-TweaksTab

    if (-not $script:TweakPresetsByName.ContainsKey($Name)) {
        Write-Log "Tweak preset '$Name' is not defined." "WARN"
        return
    }
    $Preset = $script:TweakPresetsByName[$Name]

    foreach ($checkBox in $script:TweakCheckboxes) { $checkBox.IsChecked = $false }

    $selectedCount = 0
    $missingIds = New-Object System.Collections.ArrayList
    foreach ($tweakId in @($Preset.Tweaks)) {
        $checkBox = $script:TweakById[[string]$tweakId]
        if ($checkBox) {
            $checkBox.IsChecked = $true
            $selectedCount++
        } else {
            [void]$missingIds.Add([string]$tweakId)
        }
    }

    $noun = if ($selectedCount -eq 1) { "tweak" } else { "tweaks" }
    $status = "$($Preset.Name): $selectedCount $noun selected"
    if ($missingIds.Count -gt 0) {
        $status += " ($($missingIds.Count) unknown skipped)"
        Write-Log "Tweak preset '$($Preset.Name)' skipped unknown IDs: $($missingIds -join ', ')" "WARN"
    }
    if ($lblTweakPresetStatus) { $lblTweakPresetStatus.Text = $status }
    Write-Log "Selected tweak preset '$($Preset.Name)' ($selectedCount tweaks)." "INFO"
}

function Clear-TweakSelection {
    Initialize-TweaksTab
    foreach ($checkBox in $script:TweakCheckboxes) { $checkBox.IsChecked = $false }
    if ($lblTweakPresetStatus) { $lblTweakPresetStatus.Text = "Selection cleared." }
    Write-Log "Cleared all tweak selections." "INFO"
}

function Initialize-TweaksTab {
    if ($script:TweaksInitialized) { return }

    $currentTweakCategory = $null
    foreach ($tweak in $tweaksData) {
        $category = [string]$tweak.Category
        if (-not $category) { $category = 'Other' }

        if ($category -ne $currentTweakCategory) {
            $catHeader = New-Object System.Windows.Controls.TextBlock
            $catHeader.Text = $category
            $catHeader.FontSize = 15
            $catHeader.FontWeight = "Bold"
            $catHeader.Foreground = $brushHeader
            $catHeader.Margin = "0,14,0,4"
            $pnlTweaks.Children.Add($catHeader) | Out-Null
            $currentTweakCategory = $category
        }

        $chk = New-Object System.Windows.Controls.CheckBox
        $label = [string]$tweak.Name
        if ($tweak.RequiresAdmin -eq $true) { $label += " [admin]" }
        $labelBlock = New-Object System.Windows.Controls.TextBlock
        $labelBlock.Text = "$label - $($tweak.Description)"
        $labelBlock.TextWrapping = "Wrap"
        $labelBlock.MaxWidth = 880
        $chk.Content = $labelBlock
        $chk.Tag = $tweak
        $chk.Foreground = $brushText
        $chk.Margin = "12,4,0,4"
        $pnlTweaks.Children.Add($chk) | Out-Null
        $script:TweakCheckboxes += $chk
        $script:TweakById[[string]$tweak.Id] = $chk
    }

    Initialize-TweakPresets
    $script:TweaksInitialized = $true
}

$tabMain = $window.FindName("tabMain")
$tabTweaks = $window.FindName("tabTweaks")
if ($tabMain -and $tabTweaks) {
    $tabMain.Add_SelectionChanged({
        if ($tabMain.SelectedItem -eq $tabTweaks) { Initialize-TweaksTab }
    })
}

# ---------------------------------------------------------------------------
# Background installation engine (separate runspace, never blocks the UI)
# ---------------------------------------------------------------------------
function Start-InstallJob {
    param([object[]]$Apps)

    if (-not $Apps -or $Apps.Count -eq 0) {
        Write-Log "No applications selected for installation." "WARN"
        return
    }

    $script:UiBusy = $true
    Update-InstallButton
    $btnApplyTweaks.IsEnabled = $false
    $window.Title = "STC WinUtil - Installing..."
    if ($lblHeaderStatus) { $lblHeaderStatus.Text = "WORKING" }
    Write-Log "Starting installation queue ($($Apps.Count) app(s))..." "INFO"

    $script:ProgressState.Percent = 0
    $script:ProgressState.Text = 'Starting installation queue...'
    $script:ProgressState.Detail = "0 / $($Apps.Count) apps"
    $script:ProgressState.Indeterminate = $false
    $script:LastProgressKey = ''
    Set-DownloadProgress -Percent 0 -Text 'Starting installation queue...' -Detail "0 / $($Apps.Count) apps"

    $sync = [hashtable]::Synchronized(@{
        Queue              = $script:LogQueue
        LogLock            = $script:LogLock
        Apps               = $Apps
        RemoteRepo         = $script:RemoteRepo
        FallbackRemoteRepo = $script:FallbackRemoteRepo
        InstallCommonPath  = $script:InstallCommonPath
        ProgressState      = $script:ProgressState
        InstalledNames     = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))
        RowState           = [hashtable]::Synchronized(@{})
        Done               = $false
    })

    $runspace = [runspacefactory]::CreateRunspace()
    $runspace.ApartmentState = "MTA"
    $runspace.ThreadOptions = "ReuseThread"
    $runspace.Open()
    $runspace.SessionStateProxy.SetVariable("sync", $sync)

    $ps = [powershell]::Create()
    $ps.Runspace = $runspace
    [void]$ps.AddScript({
        function BgLog {
            param([string]$Message, [string]$Level = "INFO")
            $line = "[$([DateTime]::Now.ToString('HH:mm:ss'))] [$Level] $Message"
            [System.Threading.Monitor]::Enter($sync.LogLock)
            try { $sync.Queue.Enqueue($line) }
            finally { [System.Threading.Monitor]::Exit($sync.LogLock) }
        }

        # The UI timer reads these plain values and paints the WPF progress bar
        # through $Window.Dispatcher.Invoke, so workers never touch WPF objects.
        function Set-BgProgress {
            param([int]$Percent, [string]$Text, [string]$Detail = '', [bool]$Indeterminate = $false)
            $sync.ProgressState.Percent = $Percent
            $sync.ProgressState.Text = $Text
            $sync.ProgressState.Detail = $Detail
            $sync.ProgressState.Indeterminate = $Indeterminate
        }

        function Set-RowState {
            param([string]$Key, [string]$Label, [string]$Kind)
            if (-not $Key) { return }
            $sync.RowState[$Key] = @{ Label = $Label; Kind = $Kind }
        }

        # Suppress the console progress bar: it makes Invoke-WebRequest dramatically slower.
        $ProgressPreference = 'SilentlyContinue'
        . $sync.InstallCommonPath
        $uninstallIndex = Get-StcUninstallIndex

        $logAction = { param($Message, $Level) BgLog $Message $Level }

        $installed = 0
        $skipped = 0
        $failed = 0
        $homepageOpened = 0
        $appCount = @($sync.Apps).Count
        $appIndex = 0
        $wingetPath = Resolve-StcWinget
        if (-not $wingetPath) {
            BgLog "winget is not available on this PC; catalog-only apps will fall back to their vendor pages." "WARN"
        }

        foreach ($app in $sync.Apps) {
            $appIndex++
            $position = "$appIndex / $appCount apps"
            $ok = $false
            Set-BgProgress -Percent 0 -Text "Preparing $($app.Name)..." -Detail $position

            # Three states: not installed (install), installed at or above the
            # target or target unknown (skip), installed older (update).
            $snapshot = Get-StcInstalledSnapshot -App $app -UninstallIndex $uninstallIndex
            $isInstalled = [bool]$snapshot.Installed
            $installedVersion = [string]$snapshot.Version

            $updating = $false
            if ($isInstalled) {
                $target = $null
                if ($app.TargetVersion) { $target = ConvertTo-StcVersion ([string]$app.TargetVersion) }
                $actual = ConvertTo-StcVersion $installedVersion
                if ($target -and $actual -and $actual -lt $target) {
                    $updating = $true
                    $oldText = $installedVersion
                    if (-not $oldText) { $oldText = 'older' }
                    BgLog "Updating $($app.Name) ($oldText -> $target)." "INSTALL"
                    Set-RowState ([string]$app.Key) "Updating..." 'busy'
                } else {
                    $versionText = ''
                    if ($installedVersion) { $versionText = " $installedVersion" }
                    BgLog "$($app.Name)$versionText is already installed; skipping." "SUCCESS"
                    Set-RowState ([string]$app.Key) ("Installed" + $versionText) 'installed'
                    $skipped++
                    continue
                }
            } else {
                Set-RowState ([string]$app.Key) "Preparing" 'busy'
            }

            # Refuse to pull a multi-gigabyte ISO when a different product
            # already owns the installation (for example Office 2021).
            if ($app.Conflict) {
                try {
                    $conflict = Test-AppConflict -App $app
                    if ($conflict.Conflict) {
                        BgLog $conflict.Message "ERROR"
                        $failed++
                        continue
                    }
                } catch {
                    BgLog "Could not check for conflicting software before $($app.Name): $_" "ERROR"
                    $failed++
                    continue
                }
            }

            # 1. Local NAS copy first, when the app is mirrored.
            if ($app.Cache) {
                try {
                    # nginx serves the depot at /tools/Apps/<Category>/<File>.
                    $remoteUrl = "$($sync.RemoteRepo)/$($app.Category)/$($app.File)"
                    $downloadPath = Join-Path $env:TEMP $app.File
                    BgLog "Downloading $($app.Name) from the local repository..." "DOWNLOAD"
                    Set-BgProgress -Percent 0 -Text "Downloading $($app.Name)..." -Detail $position
                    Set-RowState ([string]$app.Key) "Downloading" 'busy'

                    $progressAction = {
                        param($Percent, $Received, $TotalBytes)
                        $mb = "{0:N1} / {1:N1} MB" -f ($Received / 1MB), ($TotalBytes / 1MB)
                        if ($Percent -lt 0) {
                            $sync.ProgressState.Indeterminate = $true
                            $sync.ProgressState.Percent = 0
                            $sync.ProgressState.Text = "Downloading $($app.Name)..."
                            $sync.ProgressState.Detail = $mb
                            Set-RowState ([string]$app.Key) "Downloading" 'busy'
                        } else {
                            $sync.ProgressState.Indeterminate = $false
                            $sync.ProgressState.Percent = $Percent
                            $sync.ProgressState.Text = "Downloading $($app.Name) - $Percent%"
                            $sync.ProgressState.Detail = $mb
                            Set-RowState ([string]$app.Key) "Downloading $Percent%" 'busy'
                        }
                    }

                    $downloaded = $false
                    try {
                        Invoke-StcDownload -Uri $remoteUrl -OutFile $downloadPath -Progress $progressAction | Out-Null
                        $downloaded = $true
                    } catch {
                        if (-not $sync.FallbackRemoteRepo) { throw }
                        BgLog "Primary mirror failed for $($app.Name); retrying via the direct port." "WARN"
                        $fallbackUrl = "$($sync.FallbackRemoteRepo)/$($app.Category)/$($app.File)"
                        Invoke-StcDownload -Uri $fallbackUrl -OutFile $downloadPath -Progress $progressAction | Out-Null
                        $downloaded = $true
                    }
                    if (-not $downloaded) { throw "No download mirror could serve $($app.Name)." }

                    if (-not (Test-Path $downloadPath) -or ((Get-Item $downloadPath).Length -lt 1024)) {
                        throw "Downloaded installer is empty or corrupt."
                    }

                    $sync.ProgressState.Percent = 100
                    $sync.ProgressState.Indeterminate = $true
                    $sync.ProgressState.Text = "Installing $($app.Name)..."
                    $sync.ProgressState.Detail = $position
                    if ($updating) { Set-RowState ([string]$app.Key) "Updating" 'busy' }
                    else { Set-RowState ([string]$app.Key) "Installing" 'busy' }

                    $result = Invoke-AppInstaller -App $app -InstallerPath $downloadPath -Log $logAction -Force:$updating
                    if ($result.Skipped) { $skipped++ } else { $installed++ }
                    if ($result.Skipped) { Set-RowState ([string]$app.Key) "Installed" 'installed' }
                    else { Set-RowState ([string]$app.Key) "Installed" 'done' }
                    $note = [string]$app.Name
                    if ($result.Skipped) { $note += ' (already present)' }
                    if (-not $sync.InstalledNames.Contains($note)) { [void]$sync.InstalledNames.Add($note) }
                    $ok = $true
                } catch {
                    BgLog "Local copy of $($app.Name) failed: $_" "WARN"
                }
            }

            # 2. winget for catalog-only apps, or when the local copy failed.
            if (-not $ok -and $wingetPath -and $app.WingetId) {
                try {
                    Set-BgProgress -Percent 100 -Text "Installing $($app.Name) via winget..." -Detail $position -Indeterminate $true
                    if ($updating) { Set-RowState ([string]$app.Key) "Updating" 'busy' }
                    else { Set-RowState ([string]$app.Key) "Installing" 'busy' }
                    $result = Invoke-AppInstaller -App $app -Log $logAction -Winget -Force:$updating
                    if ($result.Skipped) { $skipped++ } else { $installed++ }
                    if ($result.Skipped) { Set-RowState ([string]$app.Key) "Installed" 'installed' }
                    else { Set-RowState ([string]$app.Key) "Installed" 'done' }
                    $note = [string]$app.Name
                    if ($result.Skipped) { $note += ' (already present)' }
                    if (-not $sync.InstalledNames.Contains($note)) { [void]$sync.InstalledNames.Add($note) }
                    $ok = $true
                } catch {
                    BgLog "winget could not install $($app.Name): $_" "WARN"
                }
            }

            # 3. Last resort: open the vendor page (cap the noise in a batch).
            if (-not $ok -and $app.Homepage) {
                if ($homepageOpened -lt 3) {
                    BgLog "Opening the vendor page for $($app.Name): $($app.Homepage)" "WARN"
                    try { Start-Process $app.Homepage; $homepageOpened++ } catch { }
                } else {
                    BgLog "No automatic installer for $($app.Name). Vendor page: $($app.Homepage)" "ERROR"
                }
                $failed++
            } elseif (-not $ok) {
                $failed++
                BgLog "No local installer, winget id or vendor page for $($app.Name)." "ERROR"
            }
            if (-not $ok) { Set-RowState ([string]$app.Key) "Failed" 'failed' }
        }

        $sync.Done = $true
        Set-BgProgress -Percent 100 -Text "Batch complete: $installed installed, $skipped skipped, $failed failed" -Detail '' -Indeterminate $false
        BgLog "Installation batch completed: $installed installed, $skipped already present, $failed failed." "SUCCESS"
    })

    $script:InstallRunspace = $runspace
    $script:InstallPS = $ps
    $script:InstallSync = $sync
    $script:InstallHandle = $ps.BeginInvoke()
}

# Event Binding: Install Selected Apps
$btnInstall.Add_Click({
    if ($script:UiBusy) { return }

    $selectedItems = @($script:AppItems | Where-Object { $_.Selected })
    if ($selectedItems.Count -eq 0) {
        Write-Log "No applications selected for installation." "WARN"
        return
    }

    $queue = New-Object System.Collections.ArrayList
    foreach ($item in $selectedItems) {
        $app = $script:AppRecords[$item.Key]
        if (-not $app) { continue }

        $targetText = ''
        $targetVersion = $script:AppTargetVersions[$item.Key]
        if ($targetVersion) { $targetText = $targetVersion.ToString() }
        [void]$queue.Add(@{
            Key              = $item.Key
            Name             = $item.Name
            File             = $item.File
            Args             = $item.Args
            Type             = $item.Type
            IsoEntry         = $app.IsoEntry
            Wait             = $item.Wait
            Category         = $item.Category
            Detect           = $app.Detect
            Conflict         = $app.Conflict
            StopProcesses    = $app.StopProcesses
            Cache            = $item.Cache
            WingetId         = $item.WingetId
            Homepage         = $item.Homepage
            TargetVersion    = $targetText
        })
    }

    Start-InstallJob -Apps $queue.ToArray()
})

# Event Binding: Apply Tweaks
$btnApplyTweaks.Add_Click({
    Initialize-TweaksTab
    Write-Log "Applying selected Windows tweaks..." "INFO"
    $selectedTweaks = @($script:TweakCheckboxes | Where-Object { $_.IsChecked -eq $true })

    if ($selectedTweaks.Count -eq 0) {
        Write-Log "No tweaks selected." "WARN"
        return
    }

    if (-not (Test-TweakAdmin)) {
        Write-Log "Running without administrator rights. Tweaks marked 'Requires admin' will fail." "WARN"
    }

    if ($chkRestorePoint -and $chkRestorePoint.IsChecked -eq $true) {
        Write-Log "Creating a System Restore point (this can take a minute)..." "INFO"
        try {
            New-TweakRestorePoint -Description "STC WinUtil - before tweaks $(Get-Date -Format 'yyyy-MM-dd HH:mm')"
            $script:LastRestorePointStatus = "Created $(Get-Date -Format 'yyyy-MM-dd HH:mm')"
            Write-Log "System Restore point created." "SUCCESS"
        } catch {
            $script:LastRestorePointStatus = 'Failed'
            Write-Log "Restore point failed: $_" "ERROR"
            $answer = [System.Windows.MessageBox]::Show(
                "Could not create a restore point:`n`n$_`n`nContinue applying tweaks anyway?",
                "STC WinUtil", "YesNo", "Warning")
            if ($answer -ne [System.Windows.MessageBoxResult]::Yes) {
                Write-Log "Tweaks cancelled." "WARN"
                return
            }
        }
    }

    $applied = 0
    $failed = 0
    $restartExplorer = $false

    foreach ($chk in $selectedTweaks) {
        $tweak = $chk.Tag
        Write-Log "Applying tweak: $($tweak.Name)" "TWEAK"

        $result = Invoke-Tweak -Tweak $tweak -Log { param($m, $l) Write-Log $m $l }
        if ($result.Success) {
            $applied++
            if (-not $script:SessionTweaksApplied.Contains([string]$tweak.Name)) {
                [void]$script:SessionTweaksApplied.Add([string]$tweak.Name)
            }
            Write-Log "Applied: $($result.Name)" "SUCCESS"
            if ($tweak.RestartExplorer -eq $true) { $restartExplorer = $true }
        } else {
            $failed++
            Write-Log "Failed: $($result.Name) - $($result.Message)" "ERROR"
        }
    }

    if ($restartExplorer) {
        Write-Log "Restarting File Explorer to apply shell changes..." "INFO"
        Restart-TweakExplorer | Out-Null
    }

    $summary = "Tweaks completed: $applied applied, $failed failed."
    if ($failed -gt 0) { Write-Log $summary "WARN" } else { Write-Log $summary "SUCCESS" }
})

# Event Binding: Undo Tweaks
$btnUndoTweaks.Add_Click({
    Initialize-TweaksTab
    $selectedTweaks = @($script:TweakCheckboxes |
        Where-Object { $_.IsChecked -eq $true } |
        ForEach-Object { $_.Tag })

    if ($selectedTweaks.Count -eq 0) {
        # Nothing ticked: revert everything that has a saved snapshot.
        $backupIds = @(Get-TweakIdsWithBackup)
        $selectedTweaks = @($tweaksData | Where-Object { $backupIds -contains [string]$_.Id })
    }

    if ($selectedTweaks.Count -eq 0) {
        Write-Log "No tweaks selected and no saved tweak backups were found." "WARN"
        [System.Windows.MessageBox]::Show(
            "Tick one or more tweaks to revert them, or apply a tweak first so a backup is saved.",
            "STC WinUtil", "OK", "Information") | Out-Null
        return
    }

    $names = ($selectedTweaks | ForEach-Object { " - $($_.Name)" }) -join "`n"
    $answer = [System.Windows.MessageBox]::Show(
        "Revert these tweaks to their saved original state?`n`n$names",
        "STC WinUtil", "YesNo", "Question")
    if ($answer -ne [System.Windows.MessageBoxResult]::Yes) { return }

    $reverted = 0
    $failed = 0
    $restartExplorer = $false

    foreach ($tweak in $selectedTweaks) {
        Write-Log "Reverting tweak: $($tweak.Name)" "TWEAK"
        $result = Invoke-TweakUndo -Tweak $tweak -Log { param($m, $l) Write-Log $m $l }
        if ($result.Success) {
            $reverted++
            if (-not $script:SessionTweaksReverted.Contains([string]$tweak.Name)) {
                [void]$script:SessionTweaksReverted.Add([string]$tweak.Name)
            }
            Write-Log "Reverted: $($result.Name)" "SUCCESS"
            if ($tweak.RestartExplorer -eq $true) { $restartExplorer = $true }
        } else {
            $failed++
            Write-Log "Could not revert $($result.Name): $($result.Message)" "ERROR"
        }
    }

    if ($restartExplorer) {
        Write-Log "Restarting File Explorer to apply shell changes..." "INFO"
        Restart-TweakExplorer | Out-Null
    }

    $summary = "Undo completed: $reverted reverted, $failed failed."
    if ($failed -gt 0) { Write-Log $summary "WARN" } else { Write-Log $summary "SUCCESS" }
})

# ---------------------------------------------------------------------------
# Network storage mounting (Repair & Tools tab)
#
# Windows 10 Pro/Enterprise and Windows 11 24H2+ block insecure guest logons,
# and Windows 11 24H2+ requires SMB signing.  Guest sessions cannot sign, so
# the connection fails with 0xC000A000 unless both client options are relaxed.
# The functions below apply the same values gpedit would write, reuse a working
# session first, and only ask for credentials when a share really needs them.
# ---------------------------------------------------------------------------
function Test-StcAdmin {
    try {
        $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
        $principal = New-Object Security.Principal.WindowsPrincipal($identity)
        return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch {
        return $false
    }
}

function Test-TcpPortDetail {
    param(
        [Parameter(Mandatory)] [string]$ComputerName,
        [int]$Port = 445,
        [int]$TimeoutMs = 2000
    )

    # Returns why a port failed, not just a boolean.  A timeout means a firewall
    # or router is dropping the SYN; an immediate error means the host answered.
    # That distinction is the whole difference between "fix your network" and
    # "fix your sign-in".
    $client = New-Object System.Net.Sockets.TcpClient
    $started = [DateTime]::UtcNow
    try {
        $iar = $client.BeginConnect($ComputerName, $Port, $null, $null)
        if (-not $iar.AsyncWaitHandle.WaitOne($TimeoutMs)) {
            return [pscustomobject]@{ Host = $ComputerName; Port = $Port; Open = $false; Reason = 'timeout'; Error = ''; Ms = [int]([DateTime]::UtcNow - $started).TotalMilliseconds }
        }
        $client.EndConnect($iar)
        return [pscustomobject]@{ Host = $ComputerName; Port = $Port; Open = $true; Reason = 'open'; Error = ''; Ms = [int]([DateTime]::UtcNow - $started).TotalMilliseconds }
    } catch {
        $ex = $_.Exception
        while ($ex.InnerException) { $ex = $ex.InnerException }
        return [pscustomobject]@{ Host = $ComputerName; Port = $Port; Open = $false; Reason = 'error'; Error = $ex.Message; Ms = [int]([DateTime]::UtcNow - $started).TotalMilliseconds }
    } finally {
        try { $client.Close() } catch { }
    }
}

function Test-TcpPort {
    param(
        [Parameter(Mandatory)] [string]$ComputerName,
        [int]$Port = 445,
        [int]$TimeoutMs = 2000
    )

    return (Test-TcpPortDetail -ComputerName $ComputerName -Port $Port -TimeoutMs $TimeoutMs).Open
}

function Get-StcSmbHostCandidates {
    # Order matters.  The address this client actually downloaded the UI from is
    # the one proven to route, so try it first (a Tailscale or ZeroTier client
    # that loaded the LAN tree still lands on a working SMB address).  Then the
    # deployment's own host, the other deployment's address, and finally the
    # mDNS name.  Every entry points at the same Samba server and shares.
    $candidates = @()
    try {
        $baseUri = [Uri][string]$script:Settings.BaseUrl
        if ($baseUri -and -not [string]::IsNullOrWhiteSpace($baseUri.Host)) { $candidates += $baseUri.Host }
    } catch { }
    foreach ($candidate in @([string]$script:Settings.SmbHost, [string]$script:Settings.SmbHostAlt, [string]$script:Settings.SmbHostName)) {
        if ([string]::IsNullOrWhiteSpace($candidate)) { continue }
        if ($candidates -notcontains $candidate) { $candidates += $candidate }
    }
    return $candidates
}

# The SMB client CIM call can take seconds on a cold or unhappy provider. A
# quick-mount burst would pay that cost on every click, so cache the result for
# a short window. Failures are cached too (as $null) to fail fast.
$script:SmbClientConfigCache = $null
$script:SmbClientConfigCacheAt = [datetime]::MinValue

function Get-StcSmbClientConfigurationCached {
    param([switch]$Refresh, [int]$MaxAgeSeconds = 300)

    if (-not $Refresh -and $script:SmbClientConfigCacheAt -ne [datetime]::MinValue) {
        if (([datetime]::UtcNow - $script:SmbClientConfigCacheAt).TotalSeconds -lt $MaxAgeSeconds) {
            return $script:SmbClientConfigCache
        }
    }

    try {
        $script:SmbClientConfigCache = Get-SmbClientConfiguration -ErrorAction Stop
    } catch {
        $script:SmbClientConfigCache = $null
    }
    $script:SmbClientConfigCacheAt = [datetime]::UtcNow
    return $script:SmbClientConfigCache
}

function Test-SmbFastReachable {
    param([int]$TimeoutMs = 1000)

    foreach ($candidate in (Get-StcSmbHostCandidates)) {
        $probe = Test-TcpPortDetail -ComputerName $candidate -Port 445 -TimeoutMs $TimeoutMs
        $state = if ($probe.Open) { 'open' } else { $probe.Reason }
        $extra = if ($probe.Error) { " [$($probe.Error)]" } else { '' }
        Write-Log ("SMB probe {0}:445 -> {1}{2} ({3} ms)" -f $candidate, $state, $extra, $probe.Ms) "INFO"
        if ($probe.Open) { return $candidate }

        # A refused connection means the host answered and 139 will refuse too,
        # so only a silent timeout is worth a second probe.
        if ($probe.Reason -ne 'timeout') { continue }

        # SMB2 also runs over the NetBIOS session service.  Some networks block
        # only 445, and Windows falls back to 139 on its own, so treat an open
        # 139 as usable instead of aborting the mount.
        $probe139 = Test-TcpPortDetail -ComputerName $candidate -Port 139 -TimeoutMs ([int]($TimeoutMs * 0.8))
        if ($probe139.Open) {
            Write-Log "SMB probe $candidate:445 is blocked but 139 is open; letting Windows use NetBIOS." "WARN"
            return $candidate
        }
    }

    return $null
}

function Get-StcSmbPolicyState {
    $state = [ordered]@{
        Supported                 = $false
        RequireSecuritySignature  = $null
        EnableSecuritySignature   = $null
        EnableInsecureGuestLogons = $null
    }

    try {
        $cfg = Get-StcSmbClientConfigurationCached
        if (-not $cfg) { throw 'Get-SmbClientConfiguration is unavailable.' }
        $state.Supported = $true
        foreach ($name in @('RequireSecuritySignature', 'EnableSecuritySignature', 'EnableInsecureGuestLogons')) {
            $prop = $cfg.PSObject.Properties[$name]
            if ($prop) { $state[$name] = [bool]$prop.Value }
        }
    } catch { }

    return [pscustomobject]$state
}

function Enable-StcSmbClientCompatibility {
    param([switch]$Quiet)

    $changed = $false
    $isAdmin = Test-StcAdmin

    # 1. Preferred API (Windows 10 1709+ / Windows 11).  -Force suppresses the
    # confirmation prompts so the mount can run unattended.
    try {
        $cfg = Get-StcSmbClientConfigurationCached
        if (-not $cfg) { throw 'Get-SmbClientConfiguration is unavailable.' }
        $needSet = $false
        if ($cfg.RequireSecuritySignature -eq $true) { $needSet = $true }
        if ($cfg.PSObject.Properties['EnableSecuritySignature'] -and $cfg.EnableSecuritySignature -eq $true) { $needSet = $true }
        if ($cfg.PSObject.Properties['EnableInsecureGuestLogons'] -and $cfg.EnableInsecureGuestLogons -ne $true) { $needSet = $true }

        if ($needSet) {
            if (-not $isAdmin) {
                Write-Log "SMB compatibility needs administrator rights. Relaunch STC WinUtil as administrator." "WARN"
                return $false
            }
            Set-SmbClientConfiguration -RequireSecuritySignature $false -EnableSecuritySignature $false -EnableInsecureGuestLogons $true -Force -ErrorAction Stop | Out-Null
            $changed = $true
            # The verification below must see the new values, not the cache.
            $script:SmbClientConfigCache = $null
            $script:SmbClientConfigCacheAt = [datetime]::MinValue
        }
    } catch {
        Write-Log "Set-SmbClientConfiguration failed: $_" "WARN"
    }

    # 2. Registry fallback / policy values.  These are the same values the
    # gpedit templates write, and they also cover builds where the cmdlet is
    # missing or partially blocked.
    if ($isAdmin) {
        try {
            $svc = 'HKLM:\SYSTEM\CurrentControlSet\Services\LanmanWorkstation\Parameters'
            if (-not (Test-Path -LiteralPath $svc)) { New-Item -Path $svc -Force -ErrorAction Stop | Out-Null }
            foreach ($pair in @(
                @{ Name = 'RequireSecuritySignature'; Value = 0 },
                @{ Name = 'EnableSecuritySignature';  Value = 0 },
                @{ Name = 'AllowInsecureGuestAuth';   Value = 1 }
            )) {
                $item = Get-ItemProperty -Path $svc -Name $pair.Name -ErrorAction SilentlyContinue
                $current = if ($item -and $item.PSObject.Properties[$pair.Name]) { $item.$($pair.Name) } else { $null }
                if ($current -ne $pair.Value) {
                    New-ItemProperty -Path $svc -Name $pair.Name -Value $pair.Value -PropertyType DWord -Force -ErrorAction Stop | Out-Null
                    $changed = $true
                }
            }

            $pol = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\LanmanWorkstation'
            if (-not (Test-Path -LiteralPath $pol)) { New-Item -Path $pol -Force -ErrorAction Stop | Out-Null }
            $polItem = Get-ItemProperty -Path $pol -Name AllowInsecureGuestAuth -ErrorAction SilentlyContinue
            $currentPol = if ($polItem -and $polItem.PSObject.Properties['AllowInsecureGuestAuth']) { $polItem.AllowInsecureGuestAuth } else { $null }
            if ($currentPol -ne 1) {
                New-ItemProperty -Path $pol -Name AllowInsecureGuestAuth -Value 1 -PropertyType DWord -Force -ErrorAction Stop | Out-Null
                $changed = $true
            }
        } catch {
            Write-Log "SMB registry fallback failed: $_" "WARN"
        }
    } elseif (-not $Quiet) {
        Write-Log "Not elevated: cannot relax SMB signing/guest policy. Use 'Run as administrator'." "WARN"
    }

    # 3. Verify what the machine actually accepted.
    $state = Get-StcSmbPolicyState
    if ($state.Supported) {
        Write-Log ("SMB client policy: RequireSecuritySignature={0}, EnableSecuritySignature={1}, EnableInsecureGuestLogons={2}" -f $state.RequireSecuritySignature, $state.EnableSecuritySignature, $state.EnableInsecureGuestLogons) "INFO"
        if ($state.RequireSecuritySignature -eq $true -or $state.EnableSecuritySignature -eq $true -or $state.EnableInsecureGuestLogons -eq $false) {
            Write-Log "SMB policy did not fully apply. A domain GPO or an older Windows build may be overriding it." "WARN"
        }
    }

    # 4. One-time security warning when values actually changed.
    if ($changed -and -not $Quiet) {
        $ack = Join-Path (Join-Path $env:APPDATA 'STCWinUtil') 'smb-policy-ack.txt'
        if (-not (Test-Path -LiteralPath $ack)) {
            try {
                New-Item -ItemType Directory -Path (Split-Path -Parent $ack) -Force | Out-Null
                $warning = "STC WinUtil enabled guest SMB access and disabled mandatory SMB signing on this PC so it can reach the shop file server.`n`nThis weakens SMB security. Use it only on the trusted shop LAN.`n`nIf this is the first run, reboot Windows once before retrying the share."
                $ownerWindow = $null
                try {
                    $ownerWindow = [System.Windows.Application]::Current.Windows | Where-Object { $_.IsActive } | Select-Object -First 1
                } catch { }
                if ($ownerWindow) {
                    [System.Windows.MessageBox]::Show($ownerWindow, $warning, "STC WinUtil - SMB compatibility", "OK", "Warning") | Out-Null
                } else {
                    [System.Windows.MessageBox]::Show($warning, "STC WinUtil - SMB compatibility", "OK", "Warning") | Out-Null
                }
                Set-Content -LiteralPath $ack -Value (Get-Date -Format o) -Encoding ASCII
            } catch { }
        }
    }

    return $changed
}

function Get-StcNetUseText {
    # Local-only call. Always available, unlike the optional SmbShare module,
    # and it cannot raise a terminating PowerShell error.
    try {
        return @(& net.exe use 2>&1 | ForEach-Object { [string]$_ })
    } catch {
        return @()
    }
}

function Test-StcNetUseHost {
    param([string[]]$Lines, [string]$HostName)
    if ([string]::IsNullOrWhiteSpace($HostName)) { return $false }
    $needle = "\\$HostName\"
    foreach ($line in @($Lines)) {
        if ($null -eq $line) { continue }
        if ($line.IndexOf($needle, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) { return $true }
    }
    return $false
}

function Clear-StcSmbSession {
    param([Parameter(Mandatory)] [string[]]$HostName)

    $names = @($HostName | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Unique)
    foreach ($name in $names) {
        # Mapped drives first. The SmbShare module is optional on newer
        # Windows builds, so never call it unguarded.
        try {
            if (Get-Command Get-SmbMapping -ErrorAction SilentlyContinue) {
                Get-SmbMapping -ErrorAction SilentlyContinue |
                    Where-Object { $_.RemotePath -like "\\$name\*" } |
                    ForEach-Object {
                        Remove-SmbMapping -RemotePath $_.RemotePath -Force -ErrorAction SilentlyContinue
                    }
            }
        } catch { }

        # Deleting the session root drops every tree connection to the server,
        # whether or not it has a drive letter.
        & net.exe use "\\$name\IPC$" /delete /y 2>&1 | Out-Null
    }

    # Give the redirector a moment to tear the sessions down. Poll net.exe
    # output instead of Get-SmbConnection: an unavailable SmbShare cmdlet used
    # to throw here and close the whole UI.
    for ($i = 0; $i -lt 4; $i++) {
        $lines = Get-StcNetUseText
        $remaining = $false
        foreach ($name in $names) {
            if (Test-StcNetUseHost -Lines $lines -HostName $name) { $remaining = $true; break }
        }
        if (-not $remaining) { break }
        Start-Sleep -Milliseconds 200
    }
}

function Format-NetUseError {
    param([int]$Code, [object]$Output)

    $detail = (($Output | Out-String).Trim() -replace "`r?`n", ' ')
    if ($detail -match '(?i)(0xC000A000|3221266432|-1073700864|STATUS_INVALID_SIGNATURE|signature is invalid|unsigned)') {
        return "Windows rejected the unsigned guest SMB session (0xC000A000).`n`nThe compatibility policy was not applied, or Windows needs a reboot. Run STC WinUtil as administrator once, reboot, and retry.`n`n$detail"
    }

    # net.exe usually exits with 2, so prefer the actual system error number it
    # printed ("System error 1219 has occurred.") when choosing the hint.
    if ($detail -match '(?i)System error (-?\d{1,9})') {
        $Code = [int]$Matches[1]
    }

    $hint = switch ($Code) {
        5    { 'Access denied. The share may require a username and password.' }
        53   { 'The server was reached, but the share was not found or is not shared with this sign-in. Protected shares such as BACKUP DATA require a server account.' }
        59   { 'Unexpected network error. If the text mentions a signature, the guest session was rejected (0xC000A000).' }
        64   { 'The network name is no longer available. Disconnect the stale session and retry.' }
        67   { 'The share name does not exist on the server.' }
        86   { 'Wrong username or password.' }
        1219 { 'Another session to this server uses different credentials.' }
        1272 { 'Blocked by security policy (guest access or SMB signing).' }
        1326 { 'Wrong username or password.' }
        default { 'See the Windows error text below.' }
    }

    return "Network sign-in failed (code $Code). $hint`n`n$detail"
}

function Resolve-StcSmbHost {
    $reachable = Test-SmbFastReachable
    if ($reachable) {
        $script:ActiveSmbHost = $reachable
        return $reachable
    }

    $hostCandidates = @(Get-StcSmbHostCandidates)
    Write-Log "No SMB endpoint answered on TCP 445 or 139: $($hostCandidates -join ', '). HTTP works, so the block is specific to SMB." "ERROR"
    throw "Cannot reach the file server from this PC.`n`nTried: $($hostCandidates -join ', ') on TCP 445 (SMB) and 139 (NetBIOS).`n`nThe web repository loads, so the server is up and this is a firewall, VPN or router rule that drops SMB traffic. Allow TCP 445 to the server, or connect through the Tailscale/VPN address, then retry."
}

function Get-StcSmbHostDisplay {
    # The host actually in use, so dialogs and log lines do not name a LAN
    # address while the mount runs over Tailscale (or the other way round).
    if ($script:ActiveSmbHost) { return [string]$script:ActiveSmbHost }
    return [string]$script:Settings.SmbHost
}

function Test-StcExistingShare {
    param([Parameter(Mandatory)] [string]$ShareName)

    # Any established Windows session to the server can open another share if
    # that identity has access.  Do not require an existing connection to this
    # exact share: Explorer usually has one session for SOFTWARE, which is
    # enough to read the backup share for the service account.  Directory.Exists reuses that
    # session instead of forcing a new guest sign-in (error 1219).
    $share = $ShareName.Trim('\')
    $candidates = @(Get-StcSmbHostCandidates)

    # Never touch a UNC path before a session exists: on newer Windows builds an
    # unauthenticated probe can sit in the redirector (or hide a credential
    # prompt behind the window). net.exe lists the sessions this logon can use.
    $netUseLines = Get-StcNetUseText
    foreach ($candidate in $candidates) {
        if (-not (Test-StcNetUseHost -Lines $netUseLines -HostName $candidate)) { continue }
        $unc = "\\$candidate\$share"
        try {
            if ([System.IO.Directory]::Exists($unc)) { return $unc }
        } catch { }
    }

    return $null
}

function Invoke-StcGuestConnect {
    param(
        [Parameter(Mandatory)] [string]$Unc,
        [string]$DriveLetter
    )

    $letter = ''
    if ($DriveLetter) {
        $letter = $DriveLetter.Trim().TrimEnd(':').ToUpper()
        if ($letter -notmatch '^[A-Z]$') { throw 'Drive letter must be a single letter, for example Z.' }
        if (Test-Path -LiteralPath "${letter}:\") { throw "Drive ${letter}: is already in use." }
    }

    # net.exe's explicit empty password is the reliable non-interactive guest
    # form.  The share name is validated by Connect-StcShare before this point,
    # so it cannot inject cmd metacharacters.
    $cmd = if ($letter) {
        'net use {0}: "{1}" /user:guest "" /persistent:no' -f $letter, $Unc
    } else {
        'net use "{0}" /user:guest "" /persistent:no' -f $Unc
    }
    $output = & cmd.exe /d /c $cmd 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw (Format-NetUseError -Code $LASTEXITCODE -Output $output)
    }

    # Give the redirector a moment to publish the mapping.
    for ($i = 0; $i -lt 6; $i++) {
        if (Test-Path -LiteralPath $Unc -ErrorAction SilentlyContinue) { break }
        Start-Sleep -Milliseconds 250
    }

    $target = if ($letter) { "${letter}:" } else { $Unc }
    if (-not [System.IO.Directory]::Exists($target)) {
        throw "Connected to $Unc but the folder cannot be listed. The share may be empty or guest access may be denied."
    }
    return $target
}

function Invoke-StcBareConnect {
    param(
        [Parameter(Mandatory)] [string]$Unc,
        [string]$DriveLetter
    )

    # No /user argument: the SMB redirector tries the current Windows account,
    # then any credential saved in Credential Manager by an earlier sign-in.
    $letter = ''
    if ($DriveLetter) {
        $letter = $DriveLetter.Trim().TrimEnd(':').ToUpper()
        if ($letter -notmatch '^[A-Z]$') { throw 'Drive letter must be a single letter, for example Z.' }
    }

    $cmd = if ($letter) {
        'net use {0}: "{1}" /persistent:no' -f $letter, $Unc
    } else {
        'net use "{0}" /persistent:no' -f $Unc
    }
    $output = & cmd.exe /d /c $cmd 2>&1
    if ($LASTEXITCODE -ne 0) { return $null }

    $target = if ($letter) { "${letter}:" } else { $Unc }
    if (-not [System.IO.Directory]::Exists($target)) { return $null }
    return $target
}

function Connect-StcShare {
    param(
        [Parameter(Mandatory)] [string]$ShareName,
        [System.Management.Automation.PSCredential]$Credential,
        [string]$DriveLetter
    )

    $share = $ShareName.Trim('\')
    if ($share -notmatch '^[A-Za-z0-9 ._()+-]+$') {
        throw "Invalid share name '$share'. Use letters, numbers, spaces, dots, underscores, parentheses, hyphens and plus signs only."
    }

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $hostName = Resolve-StcSmbHost
    Write-Log "Connect '$share': server '$hostName' reachable after $($sw.ElapsedMilliseconds) ms." "INFO"
    $unc = "\\$hostName\$share"

    # 1. Reuse a working session.  This is the normal path when Explorer or a
    # previous mount already signed in as the service account.  The identity is
    # deliberately not checked: any session that can list the folder is fine.
    $existing = Test-StcExistingShare -ShareName $share
    Write-Log "Connect '$share': existing-session probe done after $($sw.ElapsedMilliseconds) ms (found: $([bool]$existing))." "INFO"
    if ($existing) {
        $letter = ''
        if ($DriveLetter) {
            $letter = $DriveLetter.Trim().TrimEnd(':').ToUpper()
            if ($letter -notmatch '^[A-Z]$') { throw 'Drive letter must be a single letter, for example Z.' }
            if (-not (Test-Path -LiteralPath "${letter}:\")) {
                $mapped = & net.exe use "${letter}:" $existing /persistent:no 2>&1
                if ($LASTEXITCODE -ne 0) { throw (Format-NetUseError -Code $LASTEXITCODE -Output $mapped) }
            }
        }
        $target = if ($letter) { "${letter}:" } else { $existing }
        if ([System.IO.Directory]::Exists($target)) { return $target }
    }

    # 2. Try the current Windows account or a credential saved by an earlier
    # "remember sign-in".  Protected shares (BACKUP DATA) then open without
    # forcing a guest session that can only fail.
    $stored = Invoke-StcBareConnect -Unc $unc -DriveLetter $DriveLetter
    Write-Log "Connect '$share': saved-credential attempt done after $($sw.ElapsedMilliseconds) ms (found: $([bool]$stored))." "INFO"
    if ($stored) {
        Write-Log "Opened $unc with the current Windows sign-in." "INFO"
        return $stored
    }

    # 3. A new guest connection needs the compatibility policy.  Apply it
    # before the first guest attempt so Windows does not reject the session.
    Write-Log "Connect '$share': checking SMB client policy..." "INFO"
    Enable-StcSmbClientCompatibility | Out-Null
    Write-Log "Connect '$share': policy check done after $($sw.ElapsedMilliseconds) ms." "INFO"

    $letter = ''
    if ($DriveLetter) {
        $letter = $DriveLetter.Trim().TrimEnd(':').ToUpper()
        if ($letter -notmatch '^[A-Z]$') { throw 'Drive letter must be a single letter, for example Z.' }
        if (Test-Path -LiteralPath "${letter}:\") { throw "Drive ${letter}: is already in use." }
    }

    # 4. Explicit credentials (a repair-shop account) take priority when given.
    if ($Credential) {
        $user = $Credential.UserName
        if ($user -match '\\') { $user = $user.Split('\')[-1] }
        if ($user -match '@') { $user = $user.Split('@')[0] }
        $password = $Credential.GetNetworkCredential().Password

        # Explicit sign-in is the fallback path. Drop the conflicting session
        # once so Windows can use the requested identity instead of returning
        # error 1219. This is not done for the normal session/guest path.
        Clear-StcSmbSession -HostName @($hostName, [string]$script:Settings.SmbHostName)

        try {
            if ($letter) {
                New-SmbMapping -LocalPath "${letter}:" -RemotePath $unc -UserName $user -Password $password -Persistent $false -ErrorAction Stop | Out-Null
            } else {
                New-SmbMapping -RemotePath $unc -UserName $user -Password $password -Persistent $false -ErrorAction Stop | Out-Null
            }
        } catch {
            $output = & net.exe use $unc $password "/user:$user" /persistent:no 2>&1
            if ($LASTEXITCODE -ne 0) {
                throw (Format-NetUseError -Code $LASTEXITCODE -Output $output)
            }
        }
        Write-Log "Connect '$share': sign-in call completed after $($sw.ElapsedMilliseconds) ms." "INFO"

        # Do not fail the mount on Get-SmbConnection's UserName. Newer Windows
        # builds report the local logon account (for example DESKTOP\ASUS) even
        # when the server authenticated the requested account, and the cmdlet
        # can also surface a connection owned by another logon session. The
        # Directory.Exists access check below is the real verification.
        try {
            if (Get-Command Get-SmbConnection -ErrorAction SilentlyContinue) {
                $conn = @(Get-SmbConnection -ServerName $hostName -ErrorAction SilentlyContinue |
                    Where-Object { $_.ShareName -eq $share } | Select-Object -First 1)
                if ($conn) {
                    Write-Log "SMB session for '$share' reports user '$($conn.UserName)' (requested '$user')." "INFO"
                }
            }
        } catch { }

        $target = if ($letter) { "${letter}:" } else { $unc }
        if (-not [System.IO.Directory]::Exists($target)) {
            throw "Connected to $unc but the folder cannot be listed. The share may be empty or this account may not have read access."
        }
        Write-Log "Connect '$share': access check passed after $($sw.ElapsedMilliseconds) ms." "INFO"

        # Remember the sign-in so the next click opens the share directly.
        # cmdkey stores it under the current Windows user (DPAPI-protected).
        try {
            $targets = @($hostName, [string]$script:Settings.SmbHostName) |
                Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
                Select-Object -Unique
            $saved = $false
            foreach ($credTarget in $targets) {
                & cmdkey.exe "/add:$credTarget" "/user:$user" "/pass:$password" 2>&1 | Out-Null
                if ($LASTEXITCODE -eq 0) { $saved = $true }
            }
            if ($saved) {
                Write-Log "Saved the $user sign-in for $hostName; the next mount will not ask again." "INFO"
            } else {
                Write-Log "Could not save the $user sign-in in Windows Credential Manager." "WARN"
            }
        } catch {
            Write-Log "Could not save the $user sign-in: $_" "WARN"
        }

        return $target
    }

    # 5. Guest connection, with a 1219-only cleanup and one retry.
    try {
        return (Invoke-StcGuestConnect -Unc $unc -DriveLetter $DriveLetter)
    } catch {
        $message = "$_"
        if ($message -match '1219|multiple connections') {
            Clear-StcSmbSession -HostName @($hostName, [string]$script:Settings.SmbHostName)
            return (Invoke-StcGuestConnect -Unc $unc -DriveLetter $DriveLetter)
        }
        throw
    }
}

function Show-SmbCredentialDialog {
    param([string]$Message)

    $dlg = New-Object System.Windows.Window
    $dlg.Title = "Sign in to $(Get-StcSmbHostDisplay)"
    $dlg.Width = 460
    $dlg.SizeToContent = "Height"
    $dlg.WindowStartupLocation = "CenterOwner"
    $ownerWindow = $window
    try {
        $active = [System.Windows.Application]::Current.Windows | Where-Object { $_.IsActive } | Select-Object -First 1
        if ($active) { $ownerWindow = $active }
    } catch { }
    if ($ownerWindow -and $ownerWindow.IsVisible) {
        $dlg.Owner = $ownerWindow
    } else {
        $dlg.WindowStartupLocation = "CenterScreen"
    }
    # A modal prompt that opens behind the main window makes the app look
    # frozen and the close button unresponsive.
    $dlg.ShowInTaskbar = $true
    $dlg.Topmost = $true
    $dlg.ResizeMode = "NoResize"
    $dlg.Background = $brushCanvas
    $dlg.Foreground = $brushText
    $dlg.FontSize = 13

    $panel = New-Object System.Windows.Controls.StackPanel
    $panel.Margin = "18"

    $hint = New-Object System.Windows.Controls.TextBlock
    $hint.Text = if ($Message) { $Message } else { "Enter a server username and password for this share." }
    $hint.TextWrapping = "Wrap"
    $hint.Foreground = $brushHeader
    $hint.Margin = "0,0,0,12"
    $panel.Children.Add($hint) | Out-Null

    $lblUser = New-Object System.Windows.Controls.TextBlock
    $lblUser.Text = "Username"
    $lblUser.Margin = "0,4,0,4"
    $panel.Children.Add($lblUser) | Out-Null

    $txtUser = New-Object System.Windows.Controls.TextBox
    $txtUser.Text = [string]$script:Settings.SmbUser
    $txtUser.Padding = "6"
    $txtUser.Background = $brushCanvas
    $txtUser.Foreground = $brushText
    $txtUser.BorderBrush = $brushInput
    $txtUser.CaretBrush = $brushHeader
    $panel.Children.Add($txtUser) | Out-Null

    $lblPass = New-Object System.Windows.Controls.TextBlock
    $lblPass.Text = "Password"
    $lblPass.Margin = "0,10,0,4"
    $panel.Children.Add($lblPass) | Out-Null

    $txtPass = New-Object System.Windows.Controls.PasswordBox
    $txtPass.Padding = "6"
    $txtPass.Background = $brushCanvas
    $txtPass.Foreground = $brushText
    $txtPass.BorderBrush = $brushInput
    $panel.Children.Add($txtPass) | Out-Null

    $lblStatus = New-Object System.Windows.Controls.TextBlock
    $lblStatus.Text = ""
    $lblStatus.Foreground = $brushDanger
    $lblStatus.TextWrapping = "Wrap"
    $lblStatus.Margin = "0,10,0,0"
    $panel.Children.Add($lblStatus) | Out-Null

    $btnRow = New-Object System.Windows.Controls.StackPanel
    $btnRow.Orientation = "Horizontal"
    $btnRow.HorizontalAlignment = "Right"
    $btnRow.Margin = "0,16,0,0"

    $btnCancel = New-Object System.Windows.Controls.Button
    $btnCancel.Content = "Cancel"
    $btnCancel.Width = 100
    $btnCancel.Margin = "0,0,10,0"
    if ($secondaryButtonStyle) { $btnCancel.Style = $secondaryButtonStyle }
    $btnCancel.IsCancel = $true
    $btnCancel.Add_Click({ $dlg.Close() })
    $btnRow.Children.Add($btnCancel) | Out-Null

    $btnOk = New-Object System.Windows.Controls.Button
    $btnOk.Content = "Sign in"
    $btnOk.Width = 100
    if ($primaryButtonStyle) { $btnOk.Style = $primaryButtonStyle }
    $btnOk.IsDefault = $true
    $btnRow.Children.Add($btnOk) | Out-Null

    $script:DlgCredential = $null
    $btnOk.Add_Click({
        $user = $txtUser.Text.Trim()
        if (-not $user) {
            $lblStatus.Text = "Enter a username."
            return
        }
        if ($txtPass.Password.Length -eq 0) {
            $lblStatus.Text = "Enter the password."
            return
        }

        $script:DlgCredential = New-Object System.Management.Automation.PSCredential($user, $txtPass.SecurePassword)
        $dlg.Close()
    })

    $panel.Children.Add($btnRow) | Out-Null
    $dlg.Content = $panel
    $dlg.Add_Loaded({
        try { $dlg.Activate() | Out-Null } catch { }
        try { $txtPass.Focus() | Out-Null } catch { }
    })
    [void]$dlg.ShowDialog()

    $cred = $script:DlgCredential
    $script:DlgCredential = $null
    return $cred
}

function Ensure-StcShareAccess {
    param(
        [Parameter(Mandatory)] [string]$ShareName,
        [string]$DriveLetter,
        [switch]$NoCredentialPrompt
    )

    try {
        return (Connect-StcShare -ShareName $ShareName -DriveLetter $DriveLetter)
    } catch {
        $guestError = "$_"
        Write-Log "Guest access to $ShareName failed: $guestError" "WARN"

        # Only stop here for errors a sign-in cannot fix. Guest failures caused
        # by SMB signing, 0xC000A000 or error 1272 are exactly what the server
        # account solves, so they must fall through to the credential dialog
        # instead of ending in an error box.
        if ($guestError -match 'Cannot reach TCP 445|Invalid share name|already in use|single letter') {
            [System.Windows.MessageBox]::Show($guestError, "STC WinUtil - $ShareName", "OK", "Warning") | Out-Null
            return $null
        }
    }

    # One explicit fallback: a share can be restricted to a real account (for
    # example BACKUP DATA for the "users" account).  Connect-StcShare saves a
    # successful sign-in in Credential Manager, so this is asked only once.
    # Callers with an HTTP mirror pass -NoCredentialPrompt and fall back instead.
    if ($NoCredentialPrompt) { return $null }
    $reason = ($guestError -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -First 1)
    if ($reason) {
        $reason = $reason.Trim()
        if ($reason.Length -gt 320) { $reason = $reason.Substring(0, 317) + '...' }
    }
    $hint = "Guest access to '$ShareName' is not available."
    if ($reason) { $hint += "`n`n$reason" }
    $accountHint = [string]$script:Settings.SmbUser
    if (-not $accountHint) { $accountHint = 'a server account' } else { $accountHint = "the '$accountHint' account" }
    $hint += "`n`nSign in with $accountHint. The sign-in is remembered for next time."
    $cred = Show-SmbCredentialDialog -Message $hint
    if (-not $cred) { return $null }

    try {
        return (Connect-StcShare -ShareName $ShareName -Credential $cred -DriveLetter $DriveLetter)
    } catch {
        $message = "$_"
        Write-Log "Could not sign in to $ShareName : $message" "ERROR"
        [System.Windows.MessageBox]::Show($message, "STC WinUtil - $ShareName", "OK", "Warning") | Out-Null
        return $null
    }
}

function Open-NetworkShare {
    param(
        [Parameter(Mandatory)] [string]$Label,
        [Parameter(Mandatory)] [string]$ShareName,
        [string]$SubPath,
        [switch]$NoCredentialPrompt
    )

    Write-Log "Connecting to $Label share ($ShareName)..." "INFO"
    $target = Ensure-StcShareAccess -ShareName $ShareName -NoCredentialPrompt:$NoCredentialPrompt
    if (-not $target) {
        Write-Log "Could not open $Label." "ERROR"
        return $false
    }

    if ($SubPath) {
        $relative = $SubPath.Trim('\')
        if (-not $relative -or $relative -match '(^|\\)\.\.(\\|$)') {
            Write-Log "Invalid subfolder '$SubPath' for $Label." "ERROR"
            return $false
        }
        $candidate = $target.TrimEnd('\') + '\' + $relative
        if ([System.IO.Directory]::Exists($candidate)) {
            $target = $candidate
        } else {
            Write-Log "Subfolder '$relative' was not found under $target; opening the share root." "WARN"
        }
    }

    try {
        Start-Process "explorer.exe" $target -ErrorAction Stop
        Write-Log "Opened $Label at $target" "SUCCESS"
        return $true
    } catch {
        Write-Log "Could not open $Label : $_" "ERROR"
        [System.Windows.MessageBox]::Show("$_", "STC WinUtil - $Label", "OK", "Warning") | Out-Null
        return $false
    }
}

# ---------------------------------------------------------------------------
# Background SMB mount engine
# ---------------------------------------------------------------------------
# SMB sign-in used to run inside the WPF click handler.  On a fresh Windows 11
# 24H2/26H1 install the first net.exe or SMB client call can block for a long
# time (guest logons are denied by default), which froze the dispatcher: no
# repaint and a dead close button.  The worker below runs in its own runspace,
# every native call has a hard timeout, and the UI only renders the result.
$script:SmbWorkerScript = @'
param($sync)

function BgLog {
    param([string]$Message, [string]$Level = 'INFO')
    $line = "[$([DateTime]::Now.ToString('HH:mm:ss'))] [$Level] $Message"
    [System.Threading.Monitor]::Enter($sync.LogLock)
    try {
        $sync.LogQueue.Enqueue($line)
        if ($sync.LogFile) {
            try {
                $fileLine = "[$([DateTime]::Now.ToString('yyyy-MM-dd HH:mm:ss'))] [$Level] $Message"
                [System.IO.File]::AppendAllText([string]$sync.LogFile, $fileLine + "`r`n")
            } catch { }
        }
    } finally {
        [System.Threading.Monitor]::Exit($sync.LogLock)
    }
}

function Invoke-Native {
    param([string]$File, [string]$Arguments, [int]$TimeoutMs = 20000)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $File
    $psi.Arguments = $Arguments
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    $started = [DateTime]::UtcNow
    try {
        [void]$proc.Start()
        # A command that decides to prompt for input must see EOF, not a hang.
        try { $proc.StandardInput.Close() } catch { }
        $sync.NativePid = $proc.Id
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()
        if (-not $proc.WaitForExit($TimeoutMs)) {
            try { $proc.Kill() } catch { }
            return [pscustomobject]@{
                Code = -1
                TimedOut = $true
                Ms = [int]([DateTime]::UtcNow - $started).TotalMilliseconds
                Output = "timed out after $TimeoutMs ms"
            }
        }
        $text = ''
        try { $text = [string]$outTask.Result } catch { }
        try { $text = $text + [string]$errTask.Result } catch { }
        return [pscustomobject]@{
            Code = $proc.ExitCode
            TimedOut = $false
            Ms = [int]([DateTime]::UtcNow - $started).TotalMilliseconds
            Output = $text.Trim()
        }
    } catch {
        return [pscustomobject]@{
            Code = -2
            TimedOut = $false
            Ms = [int]([DateTime]::UtcNow - $started).TotalMilliseconds
            Output = "$_"
        }
    } finally {
        $sync.NativePid = 0
        try { $proc.Dispose() } catch { }
    }
}

function Quote-NetArg {
    param([string]$Value)
    if ($null -eq $Value) { return '""' }
    # CommandLineToArgvW-style quoting: escape backslashes before quotes, then
    # double a trailing backslash so the closing quote is not escaped.
    $escaped = [regex]::Replace($Value, '(\\*)"', '$1$1\"')
    $escaped = [regex]::Replace($escaped, '(\\+)$', '$1$1')
    return '"' + $escaped + '"'
}

function Test-HostPort {
    param([string]$ComputerName, [int]$Port = 445, [int]$TimeoutMs = 1000)
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $iar = $client.BeginConnect($ComputerName, $Port, $null, $null)
        if (-not $iar.AsyncWaitHandle.WaitOne($TimeoutMs)) { return $false }
        $client.EndConnect($iar)
        return $true
    } catch {
        return $false
    } finally {
        try { $client.Close() } catch { }
    }
}

function Test-Directory {
    param([string]$Path)
    try { return [System.IO.Directory]::Exists($Path) } catch { return $false }
}

function Get-NetErrorHint {
    param([string]$Text, [int]$Code)
    $detail = (($Text -replace "`r?`n", ' ').Trim())
    if ($detail -match '(?i)timed out') {
        return "The SMB call did not answer in time. Check the server and network."
    }
    if ($detail -match '(?i)System error (-?\d{1,9})') { $Code = [int]$Matches[1] }
    $hint = switch ($Code) {
        5    { 'Access denied. The share may require a username and password.' }
        53   { 'The server was reached, but the share was not found.' }
        64   { 'The network name is no longer available. Disconnect the stale session and retry.' }
        67   { 'The share name does not exist on the server.' }
        85   { 'The local device name is already in use.' }
        86   { 'Wrong username or password.' }
        1219 { 'Another session to this server uses different credentials.' }
        1272 { 'Blocked by security policy (guest access or SMB signing).' }
        1326 { 'Wrong username or password.' }
        default { 'See the Windows error text below.' }
    }
    if (-not $detail) { return $hint }
    return "$hint`n`n$detail"
}

$result = [pscustomobject]@{ Status = 'Failed'; Target = ''; Message = ''; Host = '' }
$sync.Result = $result

$share = ([string]$sync.ShareName).Trim('\')
if (-not $share -or $share -notmatch '^[A-Za-z0-9 ._()+-]+$') {
    $result.Message = "Invalid share name '$share'."
    $sync.Result = $result
    return $result
}

$hostName = $null
foreach ($candidate in @($sync.HostCandidates)) {
    if ([string]::IsNullOrWhiteSpace($candidate)) { continue }
    if (Test-HostPort -ComputerName $candidate -Port 445 -TimeoutMs 1000) {
        $hostName = [string]$candidate
        break
    }
}
if (-not $hostName) {
    $result.Message = "Cannot reach the file server from this PC.`n`nTried: $(@($sync.HostCandidates) -join ', ') on TCP 445 (SMB).`n`nThe web repository loads, so the server is up and this is a firewall, VPN or router rule that drops SMB traffic."
    $sync.Result = $result
    return $result
}
$sync.Host = $hostName
$unc = "\\$hostName\$share"
BgLog "Mount '$share': server '$hostName' reachable."

$letter = ([string]$sync.DriveLetter).Trim().TrimEnd(':').ToUpper()
if ($letter -and $letter -notmatch '^[A-Z]$') {
    $result.Message = 'Drive letter must be a single letter, for example Z.'
    $sync.Result = $result
    return $result
}

$target = $unc
$alreadyMapped = $false
if ($letter -and (Test-Path -LiteralPath "${letter}:\")) {
    $mapList = Invoke-Native -File 'net.exe' -Arguments 'use' -TimeoutMs 5000
    $line = @($mapList.Output -split "`r?`n" | Where-Object { $_ -match ('(?i)^\s*\S+\s+' + [regex]::Escape($letter) + ':\s+') }) | Select-Object -First 1
    if ($line -and $line -match ('(?i)' + [regex]::Escape($unc)) -and (Test-Directory "${letter}:\")) {
        $target = "${letter}:"
        $alreadyMapped = $true
        BgLog "Mount '$share': drive ${letter}: already points at $unc."
    } else {
        $result.Message = "Drive ${letter}: is already in use."
        $sync.Result = $result
        return $result
    }
}

if ($sync.User) {
    # Explicit shop account: clear a conflicting session, remember the sign-in
    # with cmdkey, then mount without putting the password in a prompt.
    $user = [string]$sync.User
    $pass = [string]$sync.Password

    # Drop mapped drives to this server first: deleting only the IPC$ session
    # leaves a drive mapping holding the old identity, and the new sign-in
    # then fails with error 1219.  net.exe is used (not the SmbShare module)
    # so this stays fast and available on every supported Windows build.
    $mapList = Invoke-Native -File 'net.exe' -Arguments 'use' -TimeoutMs 5000
    $mapPattern = '(?i)^\s*\S+\s+([A-Z]):\s+' + [regex]::Escape("\\$hostName\")
    foreach ($mapLine in @($mapList.Output -split "`r?`n")) {
        if ($mapLine -match $mapPattern) {
            $null = Invoke-Native -File 'net.exe' -Arguments ('use ' + $Matches[1] + ': /delete /y') -TimeoutMs 5000
        }
    }
    $null = Invoke-Native -File 'net.exe' -Arguments ('use ' + (Quote-NetArg "\\$hostName\IPC$") + ' /delete /y') -TimeoutMs 10000

    # Remember the sign-in for every address the client may try next time
    # (LAN, Tailscale and the mDNS name all point at the same Samba server).
    $saved = $false
    foreach ($credTarget in @($hostName) + @($sync.HostCandidates)) {
        if ([string]::IsNullOrWhiteSpace($credTarget)) { continue }
        $ck = Invoke-Native -File 'cmdkey.exe' -Arguments ('/add:' + $credTarget + ' /user:' + (Quote-NetArg $user) + ' /pass:' + (Quote-NetArg $pass)) -TimeoutMs 10000
        if ($ck.Code -eq 0) { $saved = $true }
    }
    if (-not $saved) {
        BgLog "Mount '$share': cmdkey could not save the sign-in; using it for this mount only." 'WARN'
    }
    $signIn = Invoke-Native -File 'net.exe' -Arguments ('use ' + (Quote-NetArg $unc) + ' /persistent:no') -TimeoutMs 18000
    if ($signIn.Code -ne 0) {
        $signIn = Invoke-Native -File 'net.exe' -Arguments ('use ' + (Quote-NetArg $unc) + ' ' + (Quote-NetArg $pass) + ' /user:' + (Quote-NetArg $user) + ' /persistent:no') -TimeoutMs 18000
    }
    if ($signIn.Code -ne 0 -or -not (Test-Directory $unc)) {
        $result.Message = Get-NetErrorHint -Text $signIn.Output -Code $signIn.Code
        $sync.Result = $result
        return $result
    }
    BgLog "Mount '$share': signed in as '$user'."
} elseif (-not $alreadyMapped) {
    $list = Invoke-Native -File 'net.exe' -Arguments 'use' -TimeoutMs 5000
    $reuse = ($list.Code -eq 0 -and $list.Output -match ('(?i)' + [regex]::Escape($unc)))
    if ($reuse -and (Test-Directory $unc)) {
        BgLog "Mount '$share': reusing the existing Windows session."
    } else {
        # 1. Current Windows account or a credential saved by an earlier sign-in.
        $bare = Invoke-Native -File 'net.exe' -Arguments ('use ' + (Quote-NetArg $unc) + ' /persistent:no') -TimeoutMs 12000
        if ($bare.Code -eq 0 -and (Test-Directory $unc)) {
            BgLog "Mount '$share': opened with the current Windows sign-in."
        } else {
            # 2. Guest sign-in, for older Windows builds and guest-enabled shares.
            $guest = Invoke-Native -File 'net.exe' -Arguments ('use ' + (Quote-NetArg $unc) + ' /user:guest "" /persistent:no') -TimeoutMs 12000
            if ($guest.Code -ne 0 -or -not (Test-Directory $unc)) {
                if ($bare.TimedOut -or $guest.TimedOut) {
                    # A credential cannot fix a redirector that never answers;
                    # report the timeout instead of prompting for a sign-in.
                    $result.Message = Get-NetErrorHint -Text ($bare.Output + "`n" + $guest.Output) -Code -1
                    $sync.Result = $result
                    return $result
                }
                $reason = Get-NetErrorHint -Text $guest.Output -Code $guest.Code
                $sync.Result = [pscustomobject]@{ Status = 'NeedsCredential'; Target = ''; Message = $reason; Host = $hostName }
                return $sync.Result
            }
            BgLog "Mount '$share': opened with guest access."
        }
    }
}

if ($letter -and -not $alreadyMapped) {
    $map = Invoke-Native -File 'net.exe' -Arguments ('use ' + $letter + ': ' + (Quote-NetArg $unc) + ' /persistent:no') -TimeoutMs 18000
    if ($map.Code -ne 0) {
        $result.Message = Get-NetErrorHint -Text $map.Output -Code $map.Code
        $sync.Result = $result
        return $result
    }
    $target = "${letter}:"
}

if (-not (Test-Directory $target)) {
    $result.Message = "Connected to $unc but the folder cannot be listed. The share may be empty or this account may not have read access."
    $sync.Result = $result
    return $result
}

if ($sync.SubPath) {
    $relative = ([string]$sync.SubPath).Trim('\')
    if ($relative -and $relative -notmatch '(^|\\)\.\.(\\|$)') {
        $candidate = $target.TrimEnd('\') + '\' + $relative
        if (Test-Directory $candidate) {
            $target = $candidate
        } else {
            BgLog "Subfolder '$relative' was not found under $target; opening the share root." 'WARN'
        }
    }
}

$result.Status = 'Opened'
$result.Target = $target
$result.Host = $hostName
$sync.Result = $result
BgLog "Mount '$share': ready at $target."
return $result
'@

function Start-StcSmbMountJob {
    param(
        [Parameter(Mandatory)] [string]$Label,
        [Parameter(Mandatory)] [string]$ShareName,
        [string]$SubPath,
        [string]$DriveLetter,
        [System.Management.Automation.PSCredential]$Credential,
        [switch]$NoCredentialPrompt,
        [switch]$NoShellOpen,
        [scriptblock]$OnOpened,
        [scriptblock]$OnFailed
    )

    if ($script:SmbJob) {
        Write-Log "A share connection is already in progress ($($script:SmbJob.Label)); wait for it to finish." "WARN"
        return $false
    }

    $user = ''
    $password = ''
    if ($Credential) {
        $user = [string]$Credential.UserName
        if ($user -match '\\') { $user = $user.Split('\')[-1] }
        if ($user -match '@') { $user = $user.Split('@')[0] }
        $password = $Credential.GetNetworkCredential().Password
    }

    $sync = [hashtable]::Synchronized(@{
        LogQueue           = $script:LogQueue
        LogLock            = $script:LogLock
        LogFile            = $script:LogFile
        ShareName          = $ShareName
        SubPath            = $SubPath
        DriveLetter        = $DriveLetter
        User               = $user
        Password           = $password
        HostCandidates     = @(Get-StcSmbHostCandidates)
        NoCredentialPrompt = [bool]$NoCredentialPrompt
        Result             = $null
        Host               = ''
        NativePid          = 0
    })

    $runspace = $null
    $ps = $null
    try {
        $runspace = [runspacefactory]::CreateRunspace()
        $runspace.ApartmentState = 'MTA'
        $runspace.ThreadOptions = 'ReuseThread'
        $runspace.Open()
        $ps = [powershell]::Create()
        $ps.Runspace = $runspace
        [void]$ps.AddScript($script:SmbWorkerScript)
        [void]$ps.AddArgument($sync)
        $handle = $ps.BeginInvoke()
    } catch {
        Write-StcError "Start-StcSmbMountJob" $_
        if ($ps) { try { $ps.Dispose() } catch { } }
        if ($runspace) { try { $runspace.Dispose() } catch { } }
        return $false
    }

    $script:SmbJob = [pscustomobject]@{
        PS                 = $ps
        Runspace           = $runspace
        Handle             = $handle
        Sync               = $sync
        Label              = $Label
        Started            = [DateTime]::UtcNow
        OnOpened           = $OnOpened
        OnFailed           = $OnFailed
        NoCredentialPrompt = [bool]$NoCredentialPrompt
        NoShellOpen        = [bool]$NoShellOpen
        TimedOut           = $false
    }

    foreach ($button in @($script:SmbButtons)) {
        if ($button) { $button.IsEnabled = $false }
    }
    Write-Log "Quick mount '$Label' started in the background." "INFO"
    return $true
}

function Update-StcSmbJob {
    $job = $script:SmbJob
    if (-not $job) { return }

    if (-not $job.Handle.IsCompleted) {
        $elapsed = ([DateTime]::UtcNow - $job.Started).TotalSeconds
        if ($elapsed -ge $script:SmbWatchdogSeconds -and -not $job.TimedOut) {
            $job.TimedOut = $true
            Write-Log "Quick mount '$($job.Label)' passed $($script:SmbWatchdogSeconds) s; stopping the network call." "ERROR"
            $childPid = [int]$job.Sync.NativePid
            if ($childPid -gt 0) {
                try { Stop-Process -Id $childPid -Force -ErrorAction SilentlyContinue } catch { }
            }
        } elseif ($elapsed -ge ($script:SmbWatchdogSeconds + 10)) {
            # A .NET call such as Directory.Exists cannot be cancelled.  Drop
            # the worker so the UI stays usable; the thread ends on its own.
            Write-Log "Quick mount '$($job.Label)' did not stop; abandoning the worker." "ERROR"
            Complete-StcSmbJob -Result ([pscustomobject]@{
                Status = 'Failed'
                Target = ''
                Message = 'The SMB operation timed out. Check the network and try again.'
                Host = ''
            }) -SkipDispose
        }
        return
    }

    $result = $null
    try {
        [void]$job.PS.EndInvoke($job.Handle)
        $result = $job.Sync.Result
    } catch {
        $result = [pscustomobject]@{ Status = 'Failed'; Target = ''; Message = "$_"; Host = '' }
    }
    if ($job.TimedOut) {
        $result = [pscustomobject]@{ Status = 'Failed'; Target = ''; Message = 'The SMB operation timed out. Check the network and try again.'; Host = '' }
    }
    if (-not $result) {
        $result = [pscustomobject]@{ Status = 'Failed'; Target = ''; Message = 'The SMB worker returned no result.'; Host = '' }
    }
    Complete-StcSmbJob -Result $result
}

function Complete-StcSmbJob {
    param($Result, [switch]$SkipDispose)

    $job = $script:SmbJob
    if (-not $job) { return }

    if (-not $SkipDispose) {
        try { $job.PS.Dispose() } catch { }
        try { $job.Runspace.Dispose() } catch { }
    }
    # Clear the slot before any modal dialog so the timer cannot re-enter.
    $script:SmbJob = $null
    foreach ($button in @($script:SmbButtons)) {
        if ($button) { $button.IsEnabled = $true }
    }

    switch ([string]$Result.Status) {
        'Opened' {
            if ($Result.Host) { $script:ActiveSmbHost = [string]$Result.Host }
            Write-Log "Opened $($job.Label) at $($Result.Target)" "SUCCESS"
            if (-not $job.NoShellOpen) {
                try {
                    Start-Process "explorer.exe" $Result.Target -ErrorAction Stop
                } catch {
                    Write-Log "Could not open Explorer at $($Result.Target): $_" "WARN"
                }
            }
            if ($job.OnOpened) {
                try { & $job.OnOpened $Result.Target } catch { Write-StcError "SmbOnOpened" $_ }
            }
        }
        'NeedsCredential' {
            Write-Log "Guest access to $($job.Label) failed: $($Result.Message)" "WARN"
            if ($job.NoCredentialPrompt) {
                if ($job.OnFailed) {
                    try { & $job.OnFailed $Result } catch { Write-StcError "SmbOnFailed" $_ }
                }
                return
            }
            $reason = [string]$Result.Message
            if ($reason.Length -gt 320) { $reason = $reason.Substring(0, 317) + '...' }
            $hint = "Guest access to '$($job.Label)' is not available."
            if ($reason) { $hint += "`n`n$reason" }
            $accountHint = [string]$script:Settings.SmbUser
    if (-not $accountHint) { $accountHint = 'a server account' } else { $accountHint = "the '$accountHint' account" }
    $hint += "`n`nSign in with $accountHint. The sign-in is remembered for next time."
            $cred = Show-SmbCredentialDialog -Message $hint
            if (-not $cred) {
                Write-Log "Sign-in cancelled for $($job.Label)." "WARN"
                if ($job.OnFailed) {
                    try { & $job.OnFailed $Result } catch { Write-StcError "SmbOnFailed" $_ }
                }
                return
            }
            $started = Start-StcSmbMountJob -Label $job.Label -ShareName $job.Sync.ShareName `
                -SubPath $job.Sync.SubPath -DriveLetter $job.Sync.DriveLetter -Credential $cred `
                -NoShellOpen:$job.NoShellOpen -OnOpened $job.OnOpened -OnFailed $job.OnFailed
            if (-not $started -and $job.OnFailed) {
                try { & $job.OnFailed $Result } catch { Write-StcError "SmbOnFailed" $_ }
            }
        }
        default {
            Write-Log "Could not open $($job.Label): $($Result.Message)" "ERROR"
            if ($job.OnFailed) {
                try { & $job.OnFailed $Result } catch { Write-StcError "SmbOnFailed" $_ }
            } else {
                try {
                    $message = [string]$Result.Message
                    if (-not $message) { $message = 'The share could not be opened. See the Execution Log for details.' }
                    [System.Windows.MessageBox]::Show($message, "STC WinUtil - $($job.Label)", "OK", "Warning") | Out-Null
                } catch { }
            }
        }
    }
}

$smbTimer = New-Object System.Windows.Threading.DispatcherTimer
$smbTimer.Interval = [TimeSpan]::FromMilliseconds(200)
$smbTimer.Add_Tick({ if ($script:SmbJob) { Update-StcSmbJob } })
$smbTimer.Start()

# Event Binding: Quick share access (compact icon buttons)
$btnShareSoftware.Add_Click({
    $share = [string]$script:Settings.SoftwareShare
    if (-not $share) { Write-Log "SoftwareShare is not configured; run setup.sh." "WARN"; return }
    [void](Start-StcSmbMountJob -Label "Software" -ShareName $share)
})
$btnShareBackups.Add_Click({
    $share = [string]$script:Settings.BackupShare
    if (-not $share) { Write-Log "BackupShare is not configured; run setup.sh." "WARN"; return }
    [void](Start-StcSmbMountJob -Label "Backups" -ShareName $share)
})
$btnShareGames.Add_Click({
    $share = [string]$script:Settings.GamesShare
    if (-not $share) { Write-Log "GamesShare is not configured; run setup.sh." "WARN"; return }
    [void](Start-StcSmbMountJob -Label "Games" -ShareName $share)
})
$btnShareTesting.Add_Click({
    # Same quick-share behaviour as the buttons above; the Testing tools live in
    # the configured tools share under the configured subfolder, with the HTTP
    # mirror as fallback.
    $share = [string]$script:Settings.TestingShare
    if (-not $share) { Write-Log "TestingShare is not configured; run setup.sh." "WARN"; return }
    [void](Start-StcSmbMountJob -Label "Testing Tools" -ShareName $share -SubPath ([string]$script:Settings.TestingSubPath) -NoCredentialPrompt -OnFailed {
        param($result)

        Write-Log "Testing Tools SMB share unavailable; opening the HTTP repository instead." "WARN"
        $url = "$($script:BaseUrl)/tools/Testing/"
        try {
            Start-Process $url -ErrorAction Stop
            Write-Log "Opened the hardware stress testing tools in the browser." "INFO"
        } catch {
            Write-Log "Could not open $url : $_" "ERROR"
            [System.Windows.MessageBox]::Show("Could not open the stress-testing repository.`n`n$url`n`n$_", "STC WinUtil", "OK", "Warning") | Out-Null
        }
    })
})

# ---------------------------------------------------------------------------
# Repair & Diagnostic Toolkit (catalog-driven hardware tool cards)
# ---------------------------------------------------------------------------
$script:PendingHardwareLaunch = $null

function Get-StcHardwareStateItem {
    param([string]$ToolId)

    if ([string]::IsNullOrWhiteSpace($ToolId)) { return $null }
    if (-not $script:HardwareState.ContainsKey($ToolId)) { return $null }
    return $script:HardwareState[$ToolId]
}

function Initialize-StcRepairToolkit {
    $script:HardwareTools = @(Get-StcHardwareToolCatalog -Packages $packagesData)
    $script:HardwareState = @{}
    $script:HardwareButtons = New-Object System.Collections.ArrayList
    if (-not $pnlHardwareTools) { return }
    $pnlHardwareTools.Children.Clear()

    foreach ($tool in @($script:HardwareTools)) {
        $btn = New-Object System.Windows.Controls.Button
        $btn.Width = 104
        $btn.MinHeight = 78
        $btn.Margin = "0,0,10,10"
        $btn.Padding = New-Object System.Windows.Thickness(10, 8, 10, 8)
        $btn.Style = $secondaryButtonStyle
        $btn.HorizontalContentAlignment = 'Center'
        $btn.VerticalContentAlignment = 'Center'
        $tilePanel = New-Object System.Windows.Controls.StackPanel
        $tilePanel.Orientation = 'Vertical'
        $tilePanel.HorizontalAlignment = 'Center'
        $tilePanel.VerticalAlignment = 'Center'
        $iconBlock = New-Object System.Windows.Controls.TextBlock
        $icon = [string]$tool.Icon
        if ([string]::IsNullOrWhiteSpace($icon)) { $icon = [string][char]0xE7B8 }
        $iconBlock.Text = $icon
        $iconBlock.FontFamily = New-Object System.Windows.Media.FontFamily("Segoe MDL2 Assets")
        $iconBlock.FontSize = 19
        $iconBlock.HorizontalAlignment = 'Center'
        $iconBlock.TextAlignment = 'Center'
        [void]$tilePanel.Children.Add($iconBlock)
        $nameBlock = New-Object System.Windows.Controls.TextBlock
        $nameBlock.Text = [string]$tool.Name
        $nameBlock.FontFamily = New-Object System.Windows.Media.FontFamily("Segoe UI")
        $nameBlock.FontSize = 11
        $nameBlock.FontWeight = 'SemiBold'
        $nameBlock.TextAlignment = 'Center'
        $nameBlock.TextWrapping = 'Wrap'
        $nameBlock.Margin = '0,5,0,0'
        $nameBlock.MaxWidth = 84
        [void]$tilePanel.Children.Add($nameBlock)
        $btn.Content = $tilePanel
        $btn.Tag = [string]$tool.Id
        $btn.ToolTip = [string]$tool.Name
        $btn.Add_Click({
            param($sender, $e)
            $target = $sender
            if (-not $target) { $target = $this }
            if (-not $target) { return }
            Start-StcHardwareToolLaunch -ToolId ([string]$target.Tag)
        })

        $entry = @{
            Tool   = $tool
            Button = $btn
            Busy   = $false
        }
        $script:HardwareState[[string]$tool.Id] = $entry
        [void]$script:HardwareButtons.Add($btn)
        [void]$pnlHardwareTools.Children.Add($btn)
    }

    if ($lblToolkitStatus) {
        $lblToolkitStatus.Text = "$($script:HardwareTools.Count) tools"
    }
}

function Start-StcHardwareFile {
    param(
        [object]$Item,
        [string]$FilePath,
        [string]$WorkingDirectory
    )

    if (-not $Item -or [string]::IsNullOrWhiteSpace($FilePath)) { return $false }
    try {
        $resolved = $FilePath
        try { $resolved = (Resolve-Path -LiteralPath $FilePath -ErrorAction Stop).Path } catch { }
        $workDir = $WorkingDirectory
        if ([string]::IsNullOrWhiteSpace($workDir)) { $workDir = Split-Path -Parent $resolved }
        if (-not [string]::IsNullOrWhiteSpace($workDir) -and -not (Test-Path -LiteralPath $workDir)) {
            New-Item -ItemType Directory -Path $workDir -Force | Out-Null
        }
        Start-Process -FilePath $resolved -WorkingDirectory $workDir -ErrorAction Stop
        Write-Log "Launched $($Item.Tool.Name) from $workDir." "SUCCESS"
        return $true
    } catch {
        Write-Log "Could not launch $($Item.Tool.Name): $_" "ERROR"
        return $false
    }
}

function Start-StcHardwareWorkerJob {
    param(
        [Parameter(Mandatory)] [string]$ToolId,
        [Parameter(Mandatory)] [ValidateSet('check', 'update')] [string]$Mode,
        [switch]$LaunchAfter,
        [switch]$Background
    )

    if ($script:HardwareJob) {
        if ($script:HardwareJob.Background -and -not $Background) {
            # A background cache copy never blocks a real request; queue it.
            if (-not $script:PendingToolCache) { $script:PendingToolCache = New-Object System.Collections.ArrayList }
            [void]$script:PendingToolCache.Add(@{ ToolId = $ToolId; LaunchAfter = [bool]$LaunchAfter })
            Write-Log "Background cache is finishing; queued $ToolId next." "INFO"
            return $true
        }
        Write-Log "Hardware toolkit is busy with $($script:HardwareJob.ToolName); wait for it to finish." "WARN"
        return $false
    }
    $item = Get-StcHardwareStateItem -ToolId $ToolId
    if (-not $item) { return $false }
    if (-not $item.Tool.Url -and -not $item.Tool.HttpPath) {
        Write-Log "$($item.Tool.Name) is share-only; no update source is configured." "WARN"
        return $false
    }

    $sync = [hashtable]::Synchronized(@{
        ToolId            = $ToolId
        Mode              = $Mode
        Tool              = $item.Tool
        BaseUrl           = [string]$script:BaseUrl
        FallbackBaseUrl   = [string]$script:FallbackBaseUrl
        CacheRoot         = ''
        ModulePath        = $script:HardwareToolsPath
        InstallCommonPath = $script:InstallCommonPath
        Result            = $null
        Error             = ''
        Done              = $false
    })

    $runspace = $null
    $ps = $null
    try {
        $runspace = [runspacefactory]::CreateRunspace()
        $runspace.ApartmentState = 'MTA'
        $runspace.ThreadOptions = 'ReuseThread'
        $runspace.Open()
        $runspace.SessionStateProxy.SetVariable('sync', $sync)
        $ps = [powershell]::Create()
        $ps.Runspace = $runspace
        [void]$ps.AddScript({
            $ErrorActionPreference = 'Stop'
            try {
                . $sync.InstallCommonPath
                . $sync.ModulePath
                if ($sync.Mode -eq 'update') {
                    $sync.Result = Invoke-StcHardwareToolUpdate -Tool $sync.Tool -BaseUrl $sync.BaseUrl -FallbackBaseUrl $sync.FallbackBaseUrl -CacheRoot $sync.CacheRoot
                } else {
                    $sync.Result = Invoke-StcHardwareToolCheck -Tool $sync.Tool -BaseUrl $sync.BaseUrl -FallbackBaseUrl $sync.FallbackBaseUrl -CacheRoot $sync.CacheRoot
                }
            } catch {
                $sync.Error = "$_"
            } finally {
                $sync.Done = $true
            }
        })
        $handle = $ps.BeginInvoke()
    } catch {
        Write-StcError "Start-StcHardwareWorkerJob" $_
        if ($ps) { try { $ps.Dispose() } catch { } }
        if ($runspace) { try { $runspace.Dispose() } catch { } }
        return $false
    }

    $script:HardwareJob = [pscustomobject]@{
        PS         = $ps
        Runspace   = $runspace
        Handle     = $handle
        Sync       = $sync
        ToolId     = $ToolId
        ToolName   = [string]$item.Tool.Name
        Mode       = $Mode
        LaunchAfter = [bool]$LaunchAfter
        Background = [bool]$Background
        Started    = [DateTime]::UtcNow
        TimedOut   = $false
    }
    # A background cache copy must not block the tile; the user can keep
    # launching the tool from the share while the cache fills.
    if (-not $Background) {
        $item.Busy = $true
        if ($item.Button) { $item.Button.IsEnabled = $false }
    }
    if ($Background) {
        Write-Log "Caching $($item.Tool.Name) locally in the background..." "INFO"
    } else {
        Write-Log "Hardware tool $($item.Tool.Name): $Mode started in the background." "INFO"
    }
    return $true
}

function Update-StcHardwareJob {
    if (-not $script:HardwareJob) { return }
    $job = $script:HardwareJob

    if (-not $job.Handle.IsCompleted) {
        $elapsed = ([DateTime]::UtcNow - $job.Started).TotalSeconds
        if ($elapsed -ge 300 -and -not $job.TimedOut) {
            $job.TimedOut = $true
            Write-Log "Hardware tool $($job.ToolName) passed 300 s; abandoning the worker." "ERROR"
            $script:HardwareJob = $null
            $item = Get-StcHardwareStateItem -ToolId $job.ToolId
            if ($item) {
                $item.Busy = $false
                if ($item.Button) { $item.Button.IsEnabled = $true }
            }
            try { $job.PS.Dispose() } catch { }
            try { $job.Runspace.Dispose() } catch { }
            Start-NextPendingToolCache
        }
        return
    }

    try {
        [void]$job.PS.EndInvoke($job.Handle)
    } catch {
        if (-not $job.Sync.Error) { $job.Sync.Error = "$_" }
    }
    try { $job.PS.Dispose() } catch { }
    try { $job.Runspace.Dispose() } catch { }
    $script:HardwareJob = $null

    $item = Get-StcHardwareStateItem -ToolId $job.ToolId
    if (-not $item) { Start-NextPendingToolCache; return }
    $item.Busy = $false
    if ($item.Button) { $item.Button.IsEnabled = $true }

    if ($job.TimedOut -or $job.Sync.Error) {
        $errorText = [string]$job.Sync.Error
        if (-not $errorText) { $errorText = 'Timed out.' }
        Write-Log "Hardware tool $($job.ToolName) failed: $errorText" "ERROR"
        Start-NextPendingToolCache
        return
    }

    $result = $job.Sync.Result
    if (-not $result) {
        Write-Log "Hardware tool $($job.ToolName) returned no result." "ERROR"
        Start-NextPendingToolCache
        return
    }

    if ($job.Mode -eq 'update') {
        if ($job.Background) {
            Write-Log "Cached $($job.ToolName) locally: $($result.Message)" "INFO"
        } else {
            Write-Log "Hardware tool $($job.ToolName): $($result.Message)" "SUCCESS"
        }
        if ($job.LaunchAfter) {
            $paths = Get-StcHardwareToolPaths -Tool $item.Tool
            if ($paths.LaunchExists) {
                [void](Start-StcHardwareFile -Item $item -FilePath $paths.LaunchPath -WorkingDirectory $paths.Dir)
            }
        }
    } else {
        if ($result.Offline -eq $true) {
            Write-Log "Hardware tool $($job.ToolName): $($result.Message)" "WARN"
        } else {
            Write-Log "Hardware tool $($job.ToolName): $($result.Message)" "INFO"
        }
    }
    Start-NextPendingToolCache
}

function Start-NextPendingToolCache {
    if ($script:HardwareJob) { return }
    if (-not $script:PendingToolCache -or $script:PendingToolCache.Count -eq 0) { return }
    $next = $script:PendingToolCache[0]
    $script:PendingToolCache.RemoveAt(0)
    $nextId = [string]$next.ToolId
    $launchAfter = [bool]$next.LaunchAfter
    if ($nextId) {
        [void](Start-StcHardwareWorkerJob -ToolId $nextId -Mode 'update' -LaunchAfter:$launchAfter -Background:(-not $launchAfter))
    }
}

function Request-StcHardwareToolCache {
    param([string]$ToolId)

    $item = Get-StcHardwareStateItem -ToolId $ToolId
    if (-not $item) { return }
    $tool = $item.Tool
    if (-not $tool.Cache) { return }
    if ([string]::IsNullOrWhiteSpace($tool.Url) -and [string]::IsNullOrWhiteSpace($tool.HttpPath)) { return }
    if ($script:HardwareJob -and $script:HardwareJob.ToolId -eq $ToolId) { return }
    if (-not $script:PendingToolCache) { $script:PendingToolCache = New-Object System.Collections.ArrayList }
    foreach ($pending in $script:PendingToolCache) {
        if ([string]$pending.ToolId -eq $ToolId) { return }
    }
    [void]$script:PendingToolCache.Add(@{ ToolId = $ToolId; LaunchAfter = $false })
    Start-NextPendingToolCache
}

function Start-StcHardwareToolLaunch {
    param([string]$ToolId)

    $item = Get-StcHardwareStateItem -ToolId $ToolId
    if (-not $item) { return }
    if ($item.Busy) {
        Write-Log "$($item.Tool.Name) is busy; wait for the current operation." "WARN"
        return
    }
    $tool = $item.Tool
    if ([string]$tool.Action -eq 'mas') {
        Start-StcMasActivation
        return
    }
    $paths = Get-StcHardwareToolPaths -Tool $tool
    if ($paths.LaunchExists) {
        [void](Start-StcHardwareFile -Item $item -FilePath $paths.LaunchPath -WorkingDirectory $paths.Dir)
        return
    }

    # The Samba share is preferred over an HTTP copy: Explorer-style in-place
    # launch reads only what the app needs, with no full download or hash.
    $hasShare = (-not [string]::IsNullOrWhiteSpace($tool.ShareKey)) -and ($tool.File -or $tool.Glob)
    if ($hasShare) {
        $share = Get-StcHardwareToolShareName -Tool $tool -Settings $script:Settings
        if ($share) {
            if ($script:SmbJob) {
                Write-Log "A share connection is already in progress; wait for it to finish." "WARN"
                return
            }
            $script:PendingHardwareLaunch = @{ ToolId = [string]$tool.Id }
            $started = Start-StcSmbMountJob -Label $tool.Name -ShareName $share -SubPath ([string]$tool.SubPath) -NoShellOpen -OnOpened {
                param($target)
                $pending = $script:PendingHardwareLaunch
                $script:PendingHardwareLaunch = $null
                if (-not $pending) { return }
                $toolId = [string]$pending.ToolId
                $launchItem = Get-StcHardwareStateItem -ToolId $toolId
                if (-not $launchItem) { return }
                $launchTool = $launchItem.Tool
                $found = ''
                if ($launchTool.File) {
                    $candidate = Join-Path $target $launchTool.File
                    if (Test-Path -LiteralPath $candidate -PathType Leaf) { $found = $candidate }
                }
                if (-not $found -and $launchTool.Glob) {
                    $match = Get-ChildItem -LiteralPath $target -Filter $launchTool.Glob -File -ErrorAction SilentlyContinue |
                             Sort-Object Name -Descending |
                             Select-Object -First 1
                    if ($match) { $found = $match.FullName }
                }
                if ($found) {
                    if (Start-StcHardwareFile -Item $launchItem -FilePath $found -WorkingDirectory $target) {
                        # Fill the local cache in the background so the next
                        # launch is instant and works offline.
                        Request-StcHardwareToolCache -ToolId $toolId
                    }
                    return
                }
                Write-Log "$($launchTool.Name) was not found in $target; trying the local/HTTP copy." "WARN"
                [void](Start-StcHardwareWorkerJob -ToolId $toolId -Mode 'update' -LaunchAfter:$true)
            } -OnFailed {
                param($result)
                $pending = $script:PendingHardwareLaunch
                $script:PendingHardwareLaunch = $null
                if (-not $pending) { return }
                $toolId = [string]$pending.ToolId
                Write-Log "Share launch unavailable for tool $toolId; trying the local/HTTP copy." "WARN"
                [void](Start-StcHardwareWorkerJob -ToolId $toolId -Mode 'update' -LaunchAfter:$true)
            }
            if (-not $started) {
                $script:PendingHardwareLaunch = $null
                return
            }
            return
        }
    }

    $hasCacheSource = (-not [string]::IsNullOrWhiteSpace($tool.Url)) -or (-not [string]::IsNullOrWhiteSpace($tool.HttpPath))
    if ($tool.Cache -and $hasCacheSource) {
        Write-Log "Caching $($tool.Name) locally..." "INFO"
        [void](Start-StcHardwareWorkerJob -ToolId $ToolId -Mode 'update' -LaunchAfter:$true)
        return
    }

    Write-Log "Starting cached download for $($tool.Name)..." "INFO"
    [void](Start-StcHardwareWorkerJob -ToolId $ToolId -Mode 'update' -LaunchAfter:$true)
}

# ---------------------------------------------------------------------------
# Quick Check Up (background collector)
# ---------------------------------------------------------------------------
function Start-StcQuickCheckJob {
    if ($script:QuickCheckJob) {
        Write-Log "Quick Check Up is already running." "WARN"
        return $false
    }
    if (-not $script:QuickCheckupPath -or -not (Test-Path -LiteralPath $script:QuickCheckupPath)) {
        Write-Log "Quick Check Up module is missing: $script:QuickCheckupPath" "ERROR"
        return $false
    }
    $settingsCopy = @{
        SmbHost     = [string]$script:Settings.SmbHost
        SmbHostAlt  = [string]$script:Settings.SmbHostAlt
        SmbHostName = [string]$script:Settings.SmbHostName
    }
    $sync = [hashtable]::Synchronized(@{
        ModulePath = $script:QuickCheckupPath
        Settings   = $settingsCopy
        OutputDir  = ''
        Result     = $null
        Error      = ''
        Done       = $false
    })

    $runspace = $null
    $ps = $null
    try {
        $runspace = [runspacefactory]::CreateRunspace()
        $runspace.ApartmentState = 'MTA'
        $runspace.ThreadOptions = 'ReuseThread'
        $runspace.Open()
        $runspace.SessionStateProxy.SetVariable('sync', $sync)
        $ps = [powershell]::Create()
        $ps.Runspace = $runspace
        [void]$ps.AddScript({
            $ErrorActionPreference = 'Stop'
            try {
                . $sync.ModulePath
                $sync.Result = Get-StcQuickCheckupReport -Settings $sync.Settings -OutputDir $sync.OutputDir
            } catch {
                $sync.Error = "$_"
            } finally {
                $sync.Done = $true
            }
        })
        $handle = $ps.BeginInvoke()
    } catch {
        Write-StcError "Start-StcQuickCheckJob" $_
        if ($ps) { try { $ps.Dispose() } catch { } }
        if ($runspace) { try { $runspace.Dispose() } catch { } }
        return $false
    }

    $script:QuickCheckJob = [pscustomobject]@{
        PS       = $ps
        Runspace = $runspace
        Handle   = $handle
        Sync     = $sync
        Started  = [DateTime]::UtcNow
        TimedOut = $false
    }
    if ($btnQuickCheckup) { $btnQuickCheckup.IsEnabled = $false }
    if ($lblQuickCheckStatus) { $lblQuickCheckStatus.Text = 'Running...' }
    Write-Log "Quick Check Up started in the background." "INFO"
    return $true
}

function Show-StcQuickCheckUpPopup {
    param([object]$Result)

    if (-not $Result) { return }
    $model = ''
    $prop = $Result.PSObject.Properties['LaptopModel']
    if ($prop -and $prop.Value) { $model = [string]$prop.Value }
    if (-not $model) {
        $prop = $Result.PSObject.Properties['Model']
        if ($prop -and $prop.Value) { $model = [string]$prop.Value }
    }
    if (-not $model) { $model = 'Unknown' }
    $getValue = {
        param([string]$Name)
        $prop = $Result.PSObject.Properties[$Name]
        if ($prop -and -not [string]::IsNullOrWhiteSpace([string]$prop.Value)) { return [string]$prop.Value }
        return 'n/a'
    }
    $cpu = & $getValue 'Cpu'
    $gpu = & $getValue 'Gpu'
    $ram = & $getValue 'Ram'
    $storage = & $getValue 'Storage'
    $battery = & $getValue 'BatteryHealth'
    $wlan = & $getValue 'Wlan'

    $dlg = New-Object System.Windows.Window
    $dlg.Title = 'Quick Check Up'
    $dlg.Width = 470
    $dlg.SizeToContent = 'Height'
    $dlg.ResizeMode = 'NoResize'
    $dlg.WindowStartupLocation = 'CenterOwner'
    if ($window -and $window.IsVisible) { $dlg.Owner = $window } else { $dlg.WindowStartupLocation = 'CenterScreen' }
    $dlg.ShowInTaskbar = $false
    $dlg.Topmost = $true
    $dlg.Background = $brushCanvas
    $dlg.Foreground = $brushText
    $dlg.FontSize = 13

    $scroll = New-Object System.Windows.Controls.ScrollViewer
    $scroll.VerticalScrollBarVisibility = 'Auto'
    $scroll.MaxHeight = 560
    $panel = New-Object System.Windows.Controls.StackPanel
    $panel.Margin = '16'

    $title = New-Object System.Windows.Controls.TextBlock
    $title.Text = 'Quick Check Up'
    $title.FontSize = 17
    $title.FontWeight = 'Bold'
    $title.Foreground = $brushHeader
    [void]$panel.Children.Add($title)

    $meta = New-Object System.Windows.Controls.TextBlock
    $stamp = ''
    $prop = $Result.PSObject.Properties['GeneratedAt']
    if ($prop) { $stamp = [string]$prop.Value }
    $computer = ''
    $prop = $Result.PSObject.Properties['Computer']
    if ($prop) { $computer = [string]$prop.Value }
    $meta.Text = (@($stamp, $computer) | Where-Object { $_ }) -join '  |  '
    $meta.FontSize = 11
    $meta.Foreground = $brushMuted
    $meta.Margin = '0,2,0,0'
    [void]$panel.Children.Add($meta)

    $modelCard = New-Object System.Windows.Controls.Border
    $modelCard.Background = $brushPanel
    $modelCard.BorderBrush = $brushBorder
    $modelCard.BorderThickness = '1'
    $modelCard.CornerRadius = '6'
    $modelCard.Padding = '10,8,10,8'
    $modelCard.Margin = '0,10,0,8'
    $modelPanel = New-Object System.Windows.Controls.StackPanel
    $lblModel = New-Object System.Windows.Controls.TextBlock
    $lblModel.Text = 'Laptop model'
    $lblModel.FontSize = 11
    $lblModel.Foreground = $brushMuted
    [void]$modelPanel.Children.Add($lblModel)
    $txtModel = New-Object System.Windows.Controls.TextBlock
    $txtModel.Text = $model
    $txtModel.FontSize = 15
    $txtModel.FontWeight = 'SemiBold'
    $txtModel.TextWrapping = 'Wrap'
    $txtModel.Margin = '0,2,0,0'
    [void]$modelPanel.Children.Add($txtModel)
    $modelCard.Child = $modelPanel
    [void]$panel.Children.Add($modelCard)

    $statusCard = New-Object System.Windows.Controls.Border
    $statusCard.Background = $brushPanel
    $statusCard.BorderBrush = $brushBorder
    $statusCard.BorderThickness = '1'
    $statusCard.CornerRadius = '6'
    $statusCard.Padding = '10,8,10,4'
    $statusCard.Margin = '0,0,0,8'
    $statusGrid = New-Object System.Windows.Controls.Grid
    $c0 = New-Object System.Windows.Controls.ColumnDefinition
    $c0.Width = New-Object System.Windows.GridLength(1, [System.Windows.GridUnitType]::Star)
    $c1 = New-Object System.Windows.Controls.ColumnDefinition
    $c1.Width = New-Object System.Windows.GridLength(1, [System.Windows.GridUnitType]::Star)
    [void]$statusGrid.ColumnDefinitions.Add($c0)
    [void]$statusGrid.ColumnDefinitions.Add($c1)
    for ($rowIndex = 0; $rowIndex -lt 3; $rowIndex++) {
        $rowDef = New-Object System.Windows.Controls.RowDefinition
        $rowDef.Height = [System.Windows.GridLength]::Auto
        [void]$statusGrid.RowDefinitions.Add($rowDef)
    }
    $statusItems = @(
        @{ Label = 'CPU'; Value = $cpu },
        @{ Label = 'GPU'; Value = $gpu },
        @{ Label = 'RAM'; Value = $ram },
        @{ Label = 'STORAGE'; Value = $storage },
        @{ Label = 'BATTERY HEALTH'; Value = $battery },
        @{ Label = 'WLAN'; Value = $wlan }
    )
    for ($i = 0; $i -lt $statusItems.Count; $i++) {
        $cell = New-Object System.Windows.Controls.StackPanel
        $cell.Margin = '0,0,10,8'
        $lbl = New-Object System.Windows.Controls.TextBlock
        $lbl.Text = [string]$statusItems[$i].Label
        $lbl.FontSize = 11
        $lbl.Foreground = $brushMuted
        [void]$cell.Children.Add($lbl)
        $val = New-Object System.Windows.Controls.TextBlock
        $val.Text = [string]$statusItems[$i].Value
        $val.FontSize = 14
        $val.FontWeight = 'SemiBold'
        $val.TextWrapping = 'Wrap'
        $val.Margin = '0,2,0,0'
        [void]$cell.Children.Add($val)
        [System.Windows.Controls.Grid]::SetColumn($cell, ($i % 2))
        [System.Windows.Controls.Grid]::SetRow($cell, [int][math]::Floor($i / 2))
        [void]$statusGrid.Children.Add($cell)
    }
    $statusCard.Child = $statusGrid
    [void]$panel.Children.Add($statusCard)

    $btnRow = New-Object System.Windows.Controls.StackPanel
    $btnRow.Orientation = 'Horizontal'
    $btnRow.HorizontalAlignment = 'Right'
    $btnRow.Margin = '0,12,0,0'
    $btnCopy = New-Object System.Windows.Controls.Button
    $btnCopy.Content = 'Copy Report'
    $btnCopy.Width = 112
    $btnCopy.Margin = '0,0,8,0'
    if ($secondaryButtonStyle) { $btnCopy.Style = $secondaryButtonStyle }
    $reportText = ''
    $prop = $Result.PSObject.Properties['Report']
    if ($prop) { $reportText = [string]$prop.Value }
    $btnCopy.Tag = $reportText
    $btnCopy.Add_Click({
        if (-not $btnCopy.Tag) { return }
        try {
            [System.Windows.Clipboard]::SetText([string]$btnCopy.Tag)
            Write-Log 'Quick Check Up report copied to clipboard.' 'INFO'
        } catch {
            Write-Log "Could not copy Quick Check Up report: $_" 'ERROR'
        }
    })
    [void]$btnRow.Children.Add($btnCopy)
    $btnClose = New-Object System.Windows.Controls.Button
    $btnClose.Content = 'Close'
    $btnClose.Width = 84
    if ($primaryButtonStyle) { $btnClose.Style = $primaryButtonStyle }
    $btnClose.IsDefault = $true
    $btnClose.IsCancel = $true
    $btnClose.Add_Click({ $dlg.Close() })
    [void]$btnRow.Children.Add($btnClose)
    [void]$panel.Children.Add($btnRow)

    $scroll.Content = $panel
    $dlg.Content = $scroll
    $dlg.Add_Loaded({
        try { $dlg.Activate() | Out-Null } catch { }
    })
    [void]$dlg.ShowDialog()
}

function Update-StcQuickCheckJob {
    if (-not $script:QuickCheckJob) { return }
    $job = $script:QuickCheckJob

    if (-not $job.Handle.IsCompleted) {
        $elapsed = ([DateTime]::UtcNow - $job.Started).TotalSeconds
        if ($elapsed -ge 120) {
            Write-Log "Quick Check Up passed 120 s; abandoning the worker." "ERROR"
            $script:QuickCheckJob = $null
            if ($btnQuickCheckup) { $btnQuickCheckup.IsEnabled = $true }
            if ($lblQuickCheckStatus) { $lblQuickCheckStatus.Text = 'Timed out' }
            try { $job.PS.Dispose() } catch { }
            try { $job.Runspace.Dispose() } catch { }
        }
        return
    }

    try {
        [void]$job.PS.EndInvoke($job.Handle)
    } catch {
        if (-not $job.Sync.Error) { $job.Sync.Error = "$_" }
    }
    try { $job.PS.Dispose() } catch { }
    try { $job.Runspace.Dispose() } catch { }
    $script:QuickCheckJob = $null
    if ($btnQuickCheckup) { $btnQuickCheckup.IsEnabled = $true }

    if ($job.Sync.Error) {
        $errorText = [string]$job.Sync.Error
        if ($lblQuickCheckStatus) { $lblQuickCheckStatus.Text = 'Failed' }
        Write-Log "Quick Check Up failed: $errorText" "ERROR"
        return
    }

    $result = $job.Sync.Result
    if (-not $result) {
        if ($lblQuickCheckStatus) { $lblQuickCheckStatus.Text = 'No result' }
        Write-Log "Quick Check Up returned no result." "ERROR"
        return
    }

    $script:LastQuickCheck = $result
    if ($lblQuickCheckStatus) { $lblQuickCheckStatus.Text = 'Completed ' + (Get-Date -Format 'HH:mm:ss') }
    if ($result.SavedPath) {
        Write-Log "Quick Check Up completed; saved to $($result.SavedPath)." "SUCCESS"
    } else {
        Write-Log "Quick Check Up completed (report file could not be saved)." "SUCCESS"
    }
    Show-StcQuickCheckUpPopup -Result $result
}

$toolkitTimer = New-Object System.Windows.Threading.DispatcherTimer
$toolkitTimer.Interval = [TimeSpan]::FromMilliseconds(250)
$toolkitTimer.Add_Tick({
    Update-StcHardwareJob
    Update-StcQuickCheckJob
})
$toolkitTimer.Start()

# Event Binding: Quick Check Up
$btnQuickCheckup.Add_Click({
    [void](Start-StcQuickCheckJob)
})

Initialize-StcRepairToolkit

# Microsoft Activation Scripts (MAS) via get.activated.win
function Start-StcMasActivation {
    $isAdmin = Test-TweakAdmin
    Write-Log "MAS requested (elevated=$isAdmin)." "INFO"

    $answer = [System.Windows.MessageBox]::Show(
        "This runs 'irm https://get.activated.win | iex' in a new PowerShell window (requires internet).`n`nUse it only on a PC where the owner accepts the licensing risk. STC does not provide a Windows or Office license.`n`nContinue?",
        "Aktivasi Windows/Office (MAS)", "YesNo", "Warning")
    if ($answer -ne "Yes") {
        Write-Log "MAS activation cancelled." "INFO"
        return
    }

    # Use the absolute path: PATH entries on a customer PC can point at a
    # blocked shim.  Elevate explicitly when WinUtil itself is not elevated,
    # otherwise Start-Process returns "Access is denied" from MAS's own
    # self-elevation step.
    $psExe = Join-Path $env:SystemRoot "System32\WindowsPowerShell\v1.0\powershell.exe"
    if (-not (Test-Path -LiteralPath $psExe)) { $psExe = "powershell.exe" }
    $masArgs = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", "irm https://get.activated.win | iex")

    $launched = $false
    try {
        if ($isAdmin) {
            Start-Process -FilePath $psExe -ArgumentList $masArgs -ErrorAction Stop
        } else {
            Start-Process -FilePath $psExe -Verb RunAs -ArgumentList $masArgs -ErrorAction Stop
        }
        $launched = $true
    } catch {
        Write-Log "Start-Process failed for MAS: $($_.Exception.Message)" "WARN"
    }

    if (-not $launched -and $isAdmin) {
        # Second path: shell-execute through the .NET API, which some endpoint
        # agents allow when CreateProcess from PowerShell is denied.  Skip it
        # when elevation was required: a non-elevated window cannot activate.
        try {
            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = $psExe
            $psi.Arguments = '-NoProfile -ExecutionPolicy Bypass -Command "irm https://get.activated.win | iex"'
            $psi.UseShellExecute = $true
            [System.Diagnostics.Process]::Start($psi) | Out-Null
            $launched = $true
        } catch {
            Write-Log "MAS launch failed: $($_.Exception.Message)" "ERROR"
        }
    }

    if ($launched) {
        Write-Log "MAS launched in a new PowerShell window (elevated=$isAdmin)." "INFO"
    } else {
        [System.Windows.MessageBox]::Show(
            "MAS could not start.`n`nIf WinUtil is not running as administrator, Windows can deny the elevation prompt. Ask for an admin account, then retry.`n`nIf it is already elevated, check that antivirus or application control is not blocking PowerShell. The Execution Log has the exact error.",
            "STC WinUtil", "OK", "Warning") | Out-Null
    }
}

if (-not (Test-TweakAdmin)) {
    Write-Log "Not running as administrator. Tweaks marked 'Requires admin' will fail until the app is elevated." "WARN"
}

function Update-AppNotices {
    $messages = New-Object System.Collections.ArrayList
    if (-not (Test-StcAdmin)) {
        [void]$messages.Add("Not running as administrator: some installers will show a UAC prompt or fail.")
    }
    $wingetPath = $null
    try { $wingetPath = Resolve-StcWinget } catch { $wingetPath = $null }
    if (-not $wingetPath) {
        [void]$messages.Add("winget is not available on this PC: catalog-only apps will fall back to vendor pages.")
    }
    if (-not $pnlNotice -or -not $lblNotice) { return }
    if ($messages.Count -eq 0) {
        $pnlNotice.Visibility = [System.Windows.Visibility]::Collapsed
        return
    }
    $lblNotice.Text = ($messages -join ' ')
    $pnlNotice.Visibility = [System.Windows.Visibility]::Visible
}

Write-Log ("Environment: OS={0} build={1} PS={2} BaseUrl={3} SmbHost={4} SmbHostAlt={5}" -f `
    [Environment]::OSVersion.VersionString, `
    [Environment]::OSVersion.Version.Build, `
    $PSVersionTable.PSVersion, `
    $script:BaseUrl, `
    $script:Settings.SmbHost, `
    $script:Settings.SmbHostAlt) "INFO"
Write-Log "STC WinUtil UI initialized successfully. Ready for deployment." "INFO"

# Show Window
$window.Add_ContentRendered({ Write-StcTrace 'ui.first-paint' })
Write-StcTrace 'ui.showdialog'
[void]$window.ShowDialog()
