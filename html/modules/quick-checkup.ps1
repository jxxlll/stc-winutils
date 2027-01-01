# STC WinUtil - Quick Check Up collector.
#
# Dot-source this file and call Get-StcQuickCheckupReport from a background
# worker.  It gathers read-only hardware, security, storage, OS and network
# facts with CIM/PowerShell and returns a plain-text report.  No WPF objects are
# touched here.

function Get-StcQcSetting {
    param([object]$Settings, [string]$Key)

    if (-not $Settings -or [string]::IsNullOrWhiteSpace($Key)) { return '' }
    if ($Settings -is [hashtable]) {
        if ($Settings.ContainsKey($Key)) { return [string]$Settings[$Key] }
        return ''
    }
    $prop = $Settings.PSObject.Properties[$Key]
    if ($prop) { return [string]$prop.Value }
    return ''
}

function ConvertTo-StcQcSize {
    param([object]$Value, [string]$Suffix = '')

    if ($null -eq $Value) { return 'n/a' }
    try { $bytes = [double]$Value } catch { return 'n/a' }
    if ($bytes -le 0) { return "0$Suffix" }
    if ($bytes -ge 1GB) { return ("{0:N1} GB{1}" -f ($bytes / 1GB), $Suffix) }
    if ($bytes -ge 1MB) { return ("{0:N1} MB{1}" -f ($bytes / 1MB), $Suffix) }
    if ($bytes -ge 1KB) { return ("{0:N1} KB{1}" -f ($bytes / 1KB), $Suffix) }
    return ("{0:N0} B{1}" -f $bytes, $Suffix)
}

function ConvertTo-StcQcDate {
    param([object]$Value)

    if ($null -eq $Value) { return '' }
    if ($Value -is [datetime]) { return $Value.ToString('yyyy-MM-dd HH:mm') }
    try {
        $text = [string]$Value
        if ($text -match '^(\d{4})(\d{2})(\d{2})(\d{2})(\d{2})(\d{2})') {
            return "$($Matches[1])-$($Matches[2])-$($Matches[3]) $($Matches[4]):$($Matches[5])"
        }
        return ([datetime]$Value).ToString('yyyy-MM-dd HH:mm')
    } catch {
        return [string]$Value
    }
}

function Get-StcQcCim {
    param([string]$Class, [string]$Namespace = 'root/cimv2')

    try {
        return @(Get-CimInstance -Namespace $Namespace -ClassName $Class -ErrorAction Stop)
    } catch {
        return @()
    }
}

function Test-StcQcTcp {
    param([string]$TargetHost, [int]$Port = 445, [int]$TimeoutMs = 800)

    if ([string]::IsNullOrWhiteSpace($TargetHost)) { return $false }
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $result = $client.BeginConnect($TargetHost, $Port, $null, $null)
        if (-not $result.AsyncWaitHandle.WaitOne($TimeoutMs, $false)) { return $false }
        $client.EndConnect($result)
        return $true
    } catch {
        return $false
    } finally {
        try { $client.Close() } catch { }
    }
}

function Get-StcQcWlanSummary {
    $adapters = @()
    try {
        $adapters = @(Get-NetAdapter -Physical -ErrorAction Stop | Where-Object {
            ([string]$_.InterfaceDescription -match 'Wi-?Fi|Wireless|WLAN|802\.11') -or
            ([string]$_.Name -match 'Wi-?Fi|Wireless|WLAN') -or
            ([string]$_.NdisPhysicalMedium -match '802\.11|Native')
        })
    } catch { $adapters = @() }
    if ($adapters.Count -eq 0) {
        try {
            $adapters = @(Get-CimInstance -ClassName Win32_NetworkAdapter -ErrorAction Stop | Where-Object {
                $_.PhysicalAdapter -and (([string]$_.Name -match 'Wi-?Fi|Wireless|WLAN|802\.11') -or ([string]$_.Description -match 'Wi-?Fi|Wireless|WLAN|802\.11'))
            })
        } catch { $adapters = @() }
    }
    if ($adapters.Count -eq 0) { return 'No Wi-Fi adapter' }
    $adapter = $adapters[0]
    $status = [string]$adapter.Status
    if (-not $status -and $adapter.PSObject.Properties['NetConnectionStatus'] -and $adapter.NetConnectionStatus) {
        switch ([int]$adapter.NetConnectionStatus) {
            2 { $status = 'Up' }
            7 { $status = 'Disconnected' }
            default { $status = "Status $($adapter.NetConnectionStatus)" }
        }
    }
    if ($status -eq 'Up') {
        $ssid = ''
        try {
            $lines = @(& netsh.exe wlan show interfaces 2>$null)
            foreach ($line in $lines) {
                if ([string]$line -match '^\s*SSID\s*:\s*(.+?)\s*$') { $ssid = [string]$Matches[1]; break }
            }
        } catch { $ssid = '' }
        if ($ssid) { return "Connected - $ssid" }
        return 'Connected'
    }
    if ($status -eq 'Disconnected') { return 'Disconnected' }
    if ($status) { return $status }
    return 'Unknown'
}

function Get-StcQcBatteryReport {
    param([int]$TimeoutMs = 15000)

    $tempFile = Join-Path $env:TEMP ("stc-battery-report-" + [guid]::NewGuid().ToString('N') + ".xml")
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = 'powercfg.exe'
    $psi.Arguments = "/batteryreport /xml /output `"$tempFile`""
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $process = New-Object System.Diagnostics.Process
    $process.StartInfo = $psi
    try {
        [void]$process.Start()
        if (-not $process.WaitForExit($TimeoutMs)) {
            try { $process.Kill() } catch { }
            return $null
        }
        if ($process.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $tempFile)) { return $null }
        [xml]$document = Get-Content -LiteralPath $tempFile -Raw
        $batteryNodes = @($document.SelectNodes("//*[local-name()='Battery']"))
        if ($batteryNodes.Count -eq 0) { return $null }
        $rows = New-Object System.Collections.ArrayList
        foreach ($node in $batteryNodes) {
            $design = 0
            $full = 0
            $cycle = ''
            $name = ''
            $idAttr = $node.SelectSingleNode("@Id")
            if ($idAttr) { $name = [string]$idAttr.Value }
            $designNode = $node.SelectSingleNode("*[local-name()='DesignCapacity']")
            if ($designNode) { [void][long]::TryParse([string]$designNode.InnerText, [ref]$design) }
            $fullNode = $node.SelectSingleNode("*[local-name()='FullChargeCapacity']")
            if ($fullNode) { [void][long]::TryParse([string]$fullNode.InnerText, [ref]$full) }
            $cycleNode = $node.SelectSingleNode("*[local-name()='CycleCount']")
            if ($cycleNode) { $cycle = [string]$cycleNode.InnerText }
            if ($design -gt 0 -or $full -gt 0) {
                [void]$rows.Add([pscustomobject]@{ Name = $name; Design = $design; Full = $full; Cycle = $cycle })
            }
        }
        if ($rows.Count -gt 0) { return @($rows.ToArray()) }
        return $null
    } catch {
        return $null
    } finally {
        if ($process) { try { $process.Dispose() } catch { } }
        if (Test-Path -LiteralPath $tempFile) { Remove-Item -LiteralPath $tempFile -Force -ErrorAction SilentlyContinue }
    }
}

function Get-StcQuickCheckupReport {
    param(
        [object]$Settings,
        [string]$OutputDir,
        [int]$TimeoutMs = 15000
    )

    $sb = New-Object System.Text.StringBuilder
    $now = Get-Date
    $laptopModel = 'Unknown'
    $cpuSummary = 'Unavailable'
    $gpuSummary = 'Unavailable'
    $ramSummary = 'Unavailable'
    $storageSummary = 'Unavailable'
    $wlanSummary = 'Unavailable'
    $batteryHealthPercent = $null
    $batteryHealthText = 'n/a'
    $bitLockerOn = $false
    $bitLockerChecked = $false
    [void]$sb.AppendLine('STC WinUtil - Quick Check Up')
    [void]$sb.AppendLine('Generated : ' + $now.ToString('yyyy-MM-dd HH:mm:ss'))
    [void]$sb.AppendLine('Computer  : ' + [string]$env:COMPUTERNAME)
    [void]$sb.AppendLine('')

    # --- System identity ---------------------------------------------------
    [void]$sb.AppendLine('[System]')
    $cs = @(Get-StcQcCim -Class 'Win32_ComputerSystem')
    $csProduct = @(Get-StcQcCim -Class 'Win32_ComputerSystemProduct')
    $bios = @(Get-StcQcCim -Class 'Win32_BIOS')
    $enclosure = @(Get-StcQcCim -Class 'Win32_SystemEnclosure')
    $manufacturer = ''
    $model = ''
    if ($cs.Count -gt 0) {
        $manufacturer = [string]$cs[0].Manufacturer
        $model = [string]$cs[0].Model
    }
    $serial = ''
    if ($csProduct.Count -gt 0) { $serial = [string]$csProduct[0].IdentifyingNumber }
    $biosSerial = ''
    if ($bios.Count -gt 0) { $biosSerial = [string]$bios[0].SerialNumber }
    if (-not $serial) { $serial = $biosSerial }
    $formFactor = 'Unknown'
    if ($enclosure.Count -gt 0) {
        $types = @($enclosure[0].ChassisTypes)
        if ($types.Count -gt 0) {
            $code = [int]$types[0]
            if (@(8, 9, 10, 11, 12, 14, 18, 21) -contains $code) { $formFactor = 'Laptop / Notebook' }
            elseif (@(3, 4, 5, 6, 7, 13, 15, 16) -contains $code) { $formFactor = 'Desktop / Tower' }
        }
    }
    if ($manufacturer -and $model) { $laptopModel = ($manufacturer + ' ' + $model).Trim() }
    elseif ($model) { $laptopModel = $model }
    elseif ($manufacturer) { $laptopModel = $manufacturer }
    [void]$sb.AppendLine('Manufacturer : ' + $(if ($manufacturer) { $manufacturer } else { 'Unknown' }))
    [void]$sb.AppendLine('Model        : ' + $(if ($model) { $model } else { 'Unknown' }))
    [void]$sb.AppendLine('Serial       : ' + $(if ($serial) { $serial } else { 'Unknown' }))
    if ($biosSerial -and $biosSerial -ne $serial) {
        [void]$sb.AppendLine('BIOS serial  : ' + $biosSerial)
    }
    [void]$sb.AppendLine('Form factor  : ' + $formFactor)
    $cpuName = ''
    $cpuCores = ''
    $cpuLogical = ''
    $cpu = @(Get-StcQcCim -Class 'Win32_Processor')
    if ($cpu.Count -gt 0) {
        $cpuName = ([string]$cpu[0].Name).Trim()
        $cpuCores = [string]$cpu[0].NumberOfCores
        $cpuLogical = [string]$cpu[0].NumberOfLogicalProcessors
    }
    if ($cpuName) {
        $cpuSummary = "$cpuName ($cpuCores cores / $cpuLogical threads)"
        [void]$sb.AppendLine("CPU          : $cpuSummary")
    }
    $gpu = @(Get-StcQcCim -Class 'Win32_VideoController')
    $gpuNames = New-Object System.Collections.ArrayList
    foreach ($gpuItem in $gpu) {
        $gpuName = ([string]$gpuItem.Name).Trim()
        if ($gpuName -and -not $gpuNames.Contains($gpuName)) { [void]$gpuNames.Add($gpuName) }
    }
    if ($gpuNames.Count -gt 0) {
        $gpuSummary = ($gpuNames.ToArray() -join ', ')
        [void]$sb.AppendLine('GPU          : ' + $gpuSummary)
    }
    if ($cs.Count -gt 0 -and $cs[0].TotalPhysicalMemory) {
        $ramSummary = ConvertTo-StcQcSize -Value $cs[0].TotalPhysicalMemory
        [void]$sb.AppendLine('Memory       : ' + $ramSummary + ' installed')
    }
    if ($bios.Count -gt 0 -and $bios[0].SMBIOSBIOSVersion) {
        [void]$sb.AppendLine('BIOS         : ' + [string]$bios[0].SMBIOSBIOSVersion)
    }
    [void]$sb.AppendLine('')

    # --- OS ----------------------------------------------------------------
    [void]$sb.AppendLine('[Operating System]')
    $os = @(Get-StcQcCim -Class 'Win32_OperatingSystem')
    if ($os.Count -gt 0) {
        $o = $os[0]
        [void]$sb.AppendLine('Windows      : ' + ([string]$o.Caption).Trim())
        [void]$sb.AppendLine('Version      : ' + [string]$o.Version + ' (build ' + [string]$o.BuildNumber + ')')
        $installDate = ConvertTo-StcQcDate -Value $o.InstallDate
        if ($installDate) { [void]$sb.AppendLine('Installed    : ' + $installDate) }
        $boot = $null
        if ($o.LastBootUpTime -is [datetime]) { $boot = $o.LastBootUpTime }
        elseif ($o.LastBootUpTime) {
            try { $boot = ConvertTo-StcQcDate -Value $o.LastBootUpTime; $boot = [datetime]::Parse($boot) } catch { }
        }
        if ($boot) {
            $uptime = $now - $boot
            if ($uptime.TotalSeconds -lt 0) { $uptime = [TimeSpan]::Zero }
            [void]$sb.AppendLine(("Uptime       : {0}d {1}h {2}m (boot {3})" -f [int]$uptime.Days, $uptime.Hours, $uptime.Minutes, $boot.ToString('yyyy-MM-dd HH:mm')))
        }
        if ($o.OSArchitecture) { [void]$sb.AppendLine('Architecture : ' + [string]$o.OSArchitecture) }
    } else {
        [void]$sb.AppendLine('Windows      : unavailable (CIM query failed)')
    }
    [void]$sb.AppendLine('')

    # --- Battery -----------------------------------------------------------
    [void]$sb.AppendLine('[Battery Health]')
    $batteries = @(Get-StcQcCim -Class 'Win32_Battery')
    if ($batteries.Count -eq 0) {
        [void]$sb.AppendLine('No battery detected (desktop or virtual machine).')
    } else {
        foreach ($battery in $batteries) {
            $charge = ''
            if ($null -ne $battery.EstimatedChargeRemaining) { $charge = [string]$battery.EstimatedChargeRemaining + '%' }
            $status = ''
            switch ([int]$battery.BatteryStatus) {
                1 { $status = 'Discharging' }
                2 { $status = 'On AC / idle' }
                3 { $status = 'Fully charged' }
                4 { $status = 'Low' }
                5 { $status = 'Critical' }
                6 { $status = 'Charging' }
                7 { $status = 'Charging (high)' }
                8 { $status = 'Charging (low)' }
                9 { $status = 'Critical / charging' }
                10 { $status = 'Undefined' }
                11 { $status = 'Partially charged' }
                default { $status = 'Status ' + [string]$battery.BatteryStatus }
            }
            [void]$sb.AppendLine('Battery      : ' + [string]$battery.Name)
            [void]$sb.AppendLine("Charge       : $charge ($status)")
        }
        $report = Get-StcQcBatteryReport -TimeoutMs $TimeoutMs
        if ($report -and $report.Count -gt 0) {
            foreach ($row in $report) {
                $health = ''
                if ($row.Design -gt 0) {
                    $percent = [math]::Round(($row.Full * 100.0) / $row.Design, 1)
                    $health = ("{0}% (design {1}, full charge {2})" -f $percent, (ConvertTo-StcQcSize -Value $row.Design), (ConvertTo-StcQcSize -Value $row.Full))
                    if ($null -eq $batteryHealthPercent) {
                        $batteryHealthPercent = $percent
                        $batteryHealthText = ("{0}%" -f $percent)
                    }
                }
                [void]$sb.AppendLine('Health       : ' + $(if ($health) { $health } else { 'n/a' }))
                if ($row.Cycle) { [void]$sb.AppendLine('Cycle count  : ' + $row.Cycle) }
            }
        } else {
            $static = @(Get-StcQcCim -Class 'BatteryStaticData' -Namespace 'root/wmi')
            $full = @(Get-StcQcCim -Class 'BatteryFullChargedCapacity' -Namespace 'root/wmi')
            if ($static.Count -gt 0 -and $full.Count -gt 0) {
                $design = [long]$static[0].DesignedCapacity
                $fullCap = [long]$full[0].FullChargedCapacity
                if ($design -gt 0) {
                    $percent = [math]::Round(($fullCap * 100.0) / $design, 1)
                    [void]$sb.AppendLine("Health       : $percent% (design $(ConvertTo-StcQcSize -Value $design), full charge $(ConvertTo-StcQcSize -Value $fullCap))")
                    if ($null -eq $batteryHealthPercent) {
                        $batteryHealthPercent = $percent
                        $batteryHealthText = ("{0}%" -f $percent)
                    }
                }
            } else {
                [void]$sb.AppendLine('Health       : could not read powercfg/battery report (needs elevation or no battery)')
            }
        }
    }
    [void]$sb.AppendLine('')

    # --- Storage -----------------------------------------------------------
    [void]$sb.AppendLine('[Storage / SMART]')
    $physical = @()
    $storageParts = New-Object System.Collections.ArrayList
    try { $physical = @(Get-PhysicalDisk -ErrorAction Stop) } catch { $physical = @() }
    if ($physical.Count -gt 0) {
        foreach ($disk in $physical) {
            $health = [string]$disk.HealthStatus
            $operational = @($disk.OperationalStatus) -join ', '
            $media = [string]$disk.MediaType
            $bus = ''
            if ($disk.PSObject.Properties['BusType']) { $bus = [string]$disk.BusType }
            $diskSize = ConvertTo-StcQcSize -Value $disk.Size
            [void]$storageParts.Add("$($disk.FriendlyName) $media $diskSize ($health)".Trim())
            $line = "Disk         : $($disk.FriendlyName) | $media | $diskSize | health=$health | operational=$operational"
            if ($bus) { $line += " | bus=$bus" }
            [void]$sb.AppendLine($line)
            try {
                $counter = $disk | Get-StorageReliabilityCounter -ErrorAction Stop
                if ($counter) {
                    $parts = @()
                    if ($null -ne $counter.Temperature -and $counter.Temperature -gt 0) { $parts += "temp=$($counter.Temperature)C" }
                    if ($null -ne $counter.Wear -and $counter.Wear -ge 0) { $parts += "wear=$($counter.Wear)%" }
                    if ($null -ne $counter.PowerOnHours -and $counter.PowerOnHours -ge 0) { $parts += "power-on=$($counter.PowerOnHours)h" }
                    if ($null -ne $counter.ReadErrorsTotal) { $parts += "read-errors=$($counter.ReadErrorsTotal)" }
                    if ($null -ne $counter.WriteErrorsTotal) { $parts += "write-errors=$($counter.WriteErrorsTotal)" }
                    if ($parts.Count -gt 0) { [void]$sb.AppendLine('  Reliability: ' + ($parts -join ', ')) }
                }
            } catch { }
        }
    } else {
        $drives = @(Get-StcQcCim -Class 'Win32_DiskDrive')
        if ($drives.Count -gt 0) {
            foreach ($drive in $drives) {
                $driveSize = ConvertTo-StcQcSize -Value $drive.Size
                [void]$storageParts.Add("$($drive.Model) $driveSize ($($drive.Status))".Trim())
                [void]$sb.AppendLine("Disk         : $($drive.Model) | $driveSize | status=$($drive.Status) | interface=$($drive.InterfaceType)")
            }
        } else {
            [void]$sb.AppendLine('Disks        : unavailable (CIM query failed)')
        }
    }
    if ($storageParts.Count -gt 0) { $storageSummary = ($storageParts.ToArray() -join '; ') }
    $volumes = @(Get-StcQcCim -Class 'Win32_LogicalDisk' | Where-Object { [int]$_.DriveType -eq 3 })
    foreach ($volume in $volumes) {
        $size = [double]$volume.Size
        $free = [double]$volume.FreeSpace
        $usedPct = 0
        if ($size -gt 0) { $usedPct = [math]::Round((($size - $free) * 100.0) / $size, 1) }
        [void]$sb.AppendLine(("Volume       : {0} {1} free of {2} ({3}% used)" -f [string]$volume.DeviceID, (ConvertTo-StcQcSize -Value $free), (ConvertTo-StcQcSize -Value $size), $usedPct))
    }
    [void]$sb.AppendLine('')

    # --- Security ----------------------------------------------------------
    [void]$sb.AppendLine('[Security]')
    $bitlocker = @()
    try {
        $bitlocker = @(Get-CimInstance -Namespace 'root/CimV2/Security/MicrosoftVolumeEncryption' -ClassName 'Win32_EncryptableVolume' -ErrorAction Stop)
    } catch { $bitlocker = @() }
    if ($bitlocker.Count -gt 0) {
        $bitLockerChecked = $true
        $protMap = @{ 0 = 'Off'; 1 = 'On'; 2 = 'Unknown' }
        $convMap = @{ 0 = 'Fully decrypted'; 1 = 'Fully encrypted'; 2 = 'Encryption in progress'; 3 = 'Decryption in progress'; 4 = 'Encryption paused'; 5 = 'Decryption paused' }
        foreach ($vol in $bitlocker) {
            $drive = [string]$vol.DriveLetter
            if (-not $drive) { $drive = [string]$vol.VolumeType }
            $prot = [int]$vol.ProtectionStatus
            if ($prot -eq 1) { $bitLockerOn = $true }
            $conv = [int]$vol.ConversionStatus
            $protText = $protMap[$prot]
            if (-not $protText) { $protText = "Code $prot" }
            $convText = $convMap[$conv]
            if (-not $convText) { $convText = "Code $conv" }
            [void]$sb.AppendLine("BitLocker    : $drive protection=$protText | $convText")
        }
    } else {
        $blVols = @()
        try {
            if (Get-Command Get-BitLockerVolume -ErrorAction SilentlyContinue) {
                $blVols = @(Get-BitLockerVolume -ErrorAction Stop)
            }
        } catch { $blVols = @() }
        if ($blVols.Count -gt 0) {
            $bitLockerChecked = $true
            foreach ($bv in $blVols) {
                $blState = [string]$bv.ProtectionStatus
                if ($blState -eq 'On' -or $blState -eq '1') { $bitLockerOn = $true }
                [void]$sb.AppendLine("BitLocker    : $($bv.MountPoint) protection=$($bv.ProtectionStatus) | type=$($bv.VolumeType)")
            }
        } else {
            [void]$sb.AppendLine('BitLocker    : unavailable (needs administrator or BitLocker provider not present)')
        }
    }
    $defenderOk = $false
    try {
        $mp = Get-MpComputerStatus -ErrorAction Stop
        $defenderOk = $true
        [void]$sb.AppendLine("Defender     : real-time=$($mp.RealTimeProtectionEnabled) | antivirus=$($mp.AntivirusEnabled) | signatures=$($mp.AntivirusSignatureVersion)")
    } catch {
        [void]$sb.AppendLine('Defender     : status unavailable')
    }
    $restartPending = $false
    if (Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') { $restartPending = $true }
    if (Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') { $restartPending = $true }
    try {
        $sm = Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -Name PendingFileRenameOperations -ErrorAction SilentlyContinue
        if ($sm -and $sm.PendingFileRenameOperations) { $restartPending = $true }
    } catch { }
    [void]$sb.AppendLine('Pending reboot: ' + $(if ($restartPending) { 'Yes' } else { 'No' }))
    [void]$sb.AppendLine('')

    # --- Network / SMB -----------------------------------------------------
    [void]$sb.AppendLine('[Network / SMB]')
    $wlanSummary = Get-StcQcWlanSummary
    [void]$sb.AppendLine('WLAN         : ' + $wlanSummary)
    $addresses = @()
    try {
        $addresses = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction Stop | Where-Object {
            $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*'
        })
    } catch { $addresses = @() }
    if ($addresses.Count -gt 0) {
        foreach ($address in $addresses) {
            [void]$sb.AppendLine("IP           : $($address.InterfaceAlias): $($address.IPAddress)/$($address.PrefixLength)")
        }
    } else {
        try {
            foreach ($nic in [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
                if ($nic.OperationalStatus -ne [System.Net.NetworkInformation.OperationalStatus]::Up) { continue }
                foreach ($unicast in $nic.GetIPProperties().UnicastAddresses) {
                    if ($unicast.Address.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork) {
                        $ip = $unicast.Address.IPAddressToString
                        if ($ip -notlike '127.*' -and $ip -notlike '169.254.*') {
                            [void]$sb.AppendLine("IP           : $($nic.Name): $ip/$($unicast.PrefixLength)")
                        }
                    }
                }
            }
        } catch { [void]$sb.AppendLine('IP           : unavailable') }
    }
    try {
        $route = @(Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction Stop | Sort-Object RouteMetric, InterfaceMetric | Select-Object -First 1)
        if ($route.Count -gt 0) {
            [void]$sb.AppendLine('Gateway      : ' + [string]$route[0].NextHop + ' (' + [string]$route[0].InterfaceAlias + ')')
        }
    } catch { }
    foreach ($serviceName in @('LanmanWorkstation', 'LanmanServer')) {
        try {
            $svc = Get-Service -Name $serviceName -ErrorAction Stop
            [void]$sb.AppendLine("Service      : $serviceName = $($svc.Status)")
        } catch {
            [void]$sb.AppendLine("Service      : $serviceName = unavailable")
        }
    }
    try {
        $mappings = @(Get-SmbMapping -ErrorAction Stop)
        if ($mappings.Count -eq 0) {
            [void]$sb.AppendLine('SMB mappings : none')
        } else {
            foreach ($mapping in $mappings) {
                [void]$sb.AppendLine("SMB mapping  : $($mapping.LocalPath) -> $($mapping.RemotePath) [$($mapping.Status)]")
            }
        }
    } catch {
        try {
            $netUse = @(Get-CimInstance -ClassName Win32_MappedLogicalDisk -ErrorAction Stop)
            if ($netUse.Count -eq 0) {
                [void]$sb.AppendLine('SMB mappings : none')
            } else {
                foreach ($m in $netUse) {
                    [void]$sb.AppendLine("SMB mapping  : $($m.DeviceID) -> $($m.ProviderName)")
                }
            }
        } catch { [void]$sb.AppendLine('SMB mappings : unavailable') }
    }
    $smbHost = Get-StcQcSetting -Settings $Settings -Key 'SmbHost'
    $smbHostAlt = Get-StcQcSetting -Settings $Settings -Key 'SmbHostAlt'
    $tested = @()
    foreach ($candidateHost in @($smbHost, $smbHostAlt)) {
        if ([string]::IsNullOrWhiteSpace($candidateHost) -or ($tested -contains $candidateHost)) { continue }
        $tested += $candidateHost
        $reachable = Test-StcQcTcp -TargetHost $candidateHost -Port 445 -TimeoutMs 800
        $state = 'unreachable'
        if ($reachable) { $state = 'reachable' }
        [void]$sb.AppendLine("SMB 445      : $candidateHost $state")
    }
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('End of Quick Check Up report.')

    $reportText = $sb.ToString().TrimEnd()
    $savedPath = ''
    try {
        $dir = $OutputDir
        if ([string]::IsNullOrWhiteSpace($dir)) {
            $base = [string]$env:LOCALAPPDATA
            if ([string]::IsNullOrWhiteSpace($base)) { $base = [string]$env:TEMP }
            $dir = Join-Path $base 'STCWinUtil\reports'
        }
        if (-not (Test-Path -LiteralPath $dir)) {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
        }
        $stamp = $now.ToString('yyyyMMdd-HHmmss')
        $savedPath = Join-Path $dir ("quick-checkup-$stamp.txt")
        [System.IO.File]::WriteAllText($savedPath, $reportText + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
    } catch {
        $savedPath = ''
    }

    return [pscustomobject]@{
        Report               = $reportText
        SavedPath            = $savedPath
        GeneratedAt          = $now.ToString('yyyy-MM-dd HH:mm:ss')
        Computer             = [string]$env:COMPUTERNAME
        Model                = $laptopModel
        LaptopModel          = $laptopModel
        Cpu                  = $cpuSummary
        Gpu                  = $gpuSummary
        Ram                  = $ramSummary
        Storage              = $storageSummary
        Wlan                 = $wlanSummary
        BitLocker            = $(if ($bitLockerOn) { 'on' } else { 'off' })
        BatteryHealth        = $batteryHealthText
        BatteryHealthPercent = $batteryHealthPercent
    }
}
