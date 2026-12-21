function Get-RemoteSystemInventory {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $ComputerName,
        [Parameter(Mandatory)] [string[]] $SelectedModules,
        [string[]] $ServiceNames = @(),
        [Parameter(Mandatory)] [int] $OperationTimeoutSeconds,
        [Parameter(Mandatory)] [int] $ConnectionTimeoutSeconds
    )

    $sessionOption = New-PSSessionOption `
        -OpenTimeout ([TimeSpan]::FromSeconds($ConnectionTimeoutSeconds).TotalMilliseconds) `
        -OperationTimeout ([TimeSpan]::FromSeconds($OperationTimeoutSeconds).TotalMilliseconds)

    try {
        Invoke-Command -ComputerName $ComputerName -SessionOption $sessionOption -ErrorAction Stop -ScriptBlock {
        param($ModulesJson, $ServicesJson)

        $Modules = @(
            @(ConvertFrom-Json -InputObject $ModulesJson) |
                ForEach-Object { $_ }
        )
        $Services = @(
            @(ConvertFrom-Json -InputObject $ServicesJson) |
                ForEach-Object { $_ }
        )

        function New-InventoryRecord {
            param(
                [string] $Category,
                [string] $ItemName,
                [string] $Metric,
                $Value,
                [string] $Unit = '',
                [string] $Status = 'Collected',
                [string] $Error = ''
            )
            [pscustomobject]@{
                ComputerName = $env:COMPUTERNAME
                CollectedAt = (Get-Date).ToUniversalTime().ToString('o')
                Category = $Category
                ItemName = $ItemName
                Metric = $Metric
                Value = [string]$Value
                Unit = $Unit
                Status = $Status
                Error = $Error
            }
        }

        function Invoke-SafeModule {
            param([string] $Category, [scriptblock] $Script)
            try {
                & $Script
            } catch {
                $records.Add((New-InventoryRecord -Category $Category -ItemName $Category -Metric 'Collection' -Status 'Information Unavailable' -Error $_.Exception.Message))
            }
        }

        $records = [System.Collections.Generic.List[object]]::new()
        $hasModule = { param([string] $Name) $Modules -contains $Name }

        if (& $hasModule 'operatingSystem') {
            Invoke-SafeModule -Category 'Windows OS' -Script {
                $os = Get-CimInstance Win32_OperatingSystem
                $computerSystem = Get-CimInstance Win32_ComputerSystem
                $records.Add((New-InventoryRecord `
                    -Category 'Windows OS' `
                    -ItemName $env:COMPUTERNAME `
                    -Metric 'Operating System' `
                    -Value "$($os.Caption) ($($os.Version), build $($os.BuildNumber)); Model: $($computerSystem.Model); Domain: $($computerSystem.Domain)"))
            } | Out-Null
        }

        if (& $hasModule 'windowsUpdates') {
            Invoke-SafeModule -Category 'Windows Updates' -Script {
                $updates = @(Get-HotFix | Sort-Object InstalledOn -Descending)
                $latest = $updates | Select-Object -First 1
                if ($latest) {
                    $records.Add((New-InventoryRecord `
                        -Category 'Windows Updates' `
                        -ItemName 'Latest installed update' `
                        -Metric 'KB / Installed date' `
                        -Value "$($latest.HotFixID); $($latest.InstalledOn); $($latest.Description)"))
                } else {
                    $records.Add((New-InventoryRecord 'Windows Updates' 'Latest installed update' 'KB' '' '' 'Information Unavailable' 'No update history was returned.'))
                }
                try {
                    $updateSession = New-Object -ComObject Microsoft.Update.Session
                    $updateSearcher = $updateSession.CreateUpdateSearcher()
                    $searchResult = $updateSearcher.Search("IsInstalled=0 and Type='Software'")
                    $pendingUpdates = @($searchResult.Updates)
                    $pendingNames = @(
                        for ($index = 0; $index -lt $pendingUpdates.Count; $index++) {
                            $update = $pendingUpdates[$index]
                            $kb = @($update.KBArticleIDs) -join ',KB'
                            "$($index + 1). $($update.Title)$(if ($kb) { " [KB$kb]" })"
                        }
                    )
                    $records.Add((New-InventoryRecord `
                        -Category 'Windows Updates' `
                        -ItemName 'Pending updates' `
                        -Metric 'Update count / details' `
                        -Value "$($pendingUpdates.Count) pending`n$($pendingNames -join "`n")" `
                        -Status $(if ($pendingUpdates.Count -gt 0) { 'Warning' } else { 'Collected' }) `
                        -Error $(if ($pendingUpdates.Count -gt 0) { 'Install applicable pending updates.' } else { '' })))
                } catch {
                    $records.Add((New-InventoryRecord `
                        -Category 'Windows Updates' `
                        -ItemName 'Pending Updates' `
                        -Metric 'Availability' `
                        -Status 'Information Unavailable' `
                        -Error $_.Exception.Message))
                }
            } | Out-Null
        }

        if ((& $hasModule 'hardware')) {
            Invoke-SafeModule -Category 'CPU and RAM' -Script {
                $cpu = Get-CimInstance Win32_Processor | Select-Object -First 1
                $os = Get-CimInstance Win32_OperatingSystem
                $samples = @(Get-Counter '\Processor(_Total)\% Processor Time' -SampleInterval 1 -MaxSamples 2 -ErrorAction Stop)
                $cpuUsage = [Math]::Round(($samples | Select-Object -ExpandProperty CounterSamples | Select-Object -Last 1).CookedValue, 1)
                $totalRam = [double]$os.TotalVisibleMemorySize
                $freeRam = [double]$os.FreePhysicalMemory
                $usedRam = $totalRam - $freeRam
                $records.Add((New-InventoryRecord `
                    -Category 'CPU and RAM' `
                    -ItemName $cpu.Name `
                    -Metric 'CPU summary' `
                    -Value "$($cpu.NumberOfCores) cores / $($cpu.NumberOfLogicalProcessors) logical; CPU: $cpuUsage%"))
                $records.Add((New-InventoryRecord `
                    -Category 'CPU and RAM' `
                    -ItemName 'Physical Memory' `
                    -Metric 'RAM summary' `
                    -Value "$([Math]::Round($totalRam / 1MB, 2)) GB total; $([Math]::Round($usedRam / 1MB, 2)) GB used; $([Math]::Round($freeRam / 1MB, 2)) GB available; $([Math]::Round(($usedRam / $totalRam) * 100, 1))% used"))
            } | Out-Null
        }

        if (& $hasModule 'storage') {
            Invoke-SafeModule -Category 'Disk and Partitions' -Script {
                foreach ($disk in Get-CimInstance Win32_DiskDrive) {
                    $records.Add((New-InventoryRecord `
                        -Category 'Disk and Partitions' `
                        -ItemName "Disk $($disk.Index)" `
                        -Metric 'Physical disk' `
                        -Value "$($disk.Model); $([Math]::Round([double]$disk.Size / 1GB, 1)) GB; Health: $($disk.Status)" `
                        -Status $(if ($disk.Status -eq 'OK') { 'Collected' } else { 'Warning' }) `
                        -Error $(if ($disk.Status -eq 'OK') { '' } else { 'Review physical disk health.' })))
                }
                foreach ($volume in Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3') {
                    $capacity = [double]$volume.Size
                    $free = [double]$volume.FreeSpace
                    $used = $capacity - $free
                    $utilization = if ($capacity -gt 0) { [Math]::Round(($used / $capacity) * 100, 1) } else { 0 }
                    $diskStatus = if ($utilization -ge 90) { 'Warning' } elseif ($utilization -ge 80) { 'Attention' } else { 'Collected' }
                    $records.Add((New-InventoryRecord `
                        -Category 'Disk and Partitions' `
                        -ItemName $volume.DeviceID `
                        -Metric 'Partition' `
                        -Value "$($volume.FileSystem); $([Math]::Round($capacity / 1GB, 1)) GB total; $([Math]::Round($used / 1GB, 1)) GB used; $([Math]::Round($free / 1GB, 1)) GB free; $utilization% used" `
                        -Status $diskStatus `
                        -Error $(if ($diskStatus -ne 'Collected') { 'Disk utilization is high.' } else { '' })))
                }
            } | Out-Null
        }

        if (& $hasModule 'network') {
            Invoke-SafeModule -Category 'Network' -Script {
                $adapters = Get-CimInstance Win32_NetworkAdapterConfiguration -Filter 'IPEnabled=True'
                foreach ($adapter in $adapters) {
                    $name = if ($adapter.Description) { $adapter.Description } else { $adapter.Index }
                    $records.Add((New-InventoryRecord `
                        -Category 'Network' `
                        -ItemName $name `
                        -Metric 'Network configuration' `
                        -Value "IP: $($adapter.IPAddress -join ', '); MAC: $($adapter.MACAddress); Gateway: $($adapter.DefaultIPGateway -join ', '); DNS: $($adapter.DNSServerSearchOrder -join ', '); DHCP: $($adapter.DHCPEnabled)"))
                }
            } | Out-Null
        }

        if (& $hasModule 'services') {
            Invoke-SafeModule -Category 'Services' -Script {
                foreach ($serviceName in $Services) {
                    $service = Get-Service -Name $serviceName -ErrorAction SilentlyContinue
                    if ($service) {
                        $records.Add((New-InventoryRecord `
                            -Category 'Services' `
                            -ItemName $service.Name `
                            -Metric 'Status' `
                            -Value "$($service.Status); Startup: $($service.StartType)" `
                            -Status $(if ($service.Status -eq 'Stopped') { 'Warning' } else { 'Collected' }) `
                            -Error $(if ($service.Status -eq 'Stopped') { 'The selected service is installed but stopped.' } else { '' })))
                    } else {
                        $records.Add((New-InventoryRecord 'Services' $serviceName 'Status' 'Not Installed' '' 'Not Installed'))
                    }
                }
            } | Out-Null
        }

        if (& $hasModule 'security') {
            Invoke-SafeModule -Category 'Security' -Script {
                $firewall = Get-NetFirewallProfile -ErrorAction SilentlyContinue
                $antivirus = Get-CimInstance -Namespace root\SecurityCenter2 -Class AntiVirusProduct -ErrorAction SilentlyContinue
                $bitlocker = Get-CimInstance -Namespace Root\CIMv2\Security\MicrosoftVolumeEncryption -Class Win32_EncryptableVolume -ErrorAction SilentlyContinue
                $firewallSummary = @($firewall | ForEach-Object { "$($_.Name)=$($_.Enabled)" }) -join '; '
                $antivirusSummary = @($antivirus | ForEach-Object { $_.displayName }) -join '; '
                $bitlockerSummary = @($bitlocker | ForEach-Object { "$($_.DriveLetter)=$($_.ProtectionStatus)" }) -join '; '
                $records.Add((New-InventoryRecord `
                    -Category 'Security' `
                    -ItemName 'Endpoint protection' `
                    -Metric 'Security summary' `
                    -Value "Antivirus: $antivirusSummary; Firewall: $firewallSummary; BitLocker: $bitlockerSummary" `
                    -Status $(if ([string]::IsNullOrWhiteSpace($antivirusSummary)) { 'Warning' } else { 'Collected' }) `
                    -Error $(if ([string]::IsNullOrWhiteSpace($antivirusSummary)) { 'No antivirus product was returned by SecurityCenter2.' } else { '' })))
                try {
                    $tpm = Get-Tpm
                    $tpmValue = "TPM present: $($tpm.TpmPresent); ready: $($tpm.TpmReady)"
                } catch {
                    $tpmValue = 'TPM: information unavailable'
                }
                try {
                    $secureBootValue = "Secure Boot: $(Confirm-SecureBootUEFI)"
                } catch {
                    $secureBootValue = 'Secure Boot: information unavailable'
                }
                $records.Add((New-InventoryRecord 'Security' 'Platform security' 'TPM / Secure Boot' "$tpmValue; $secureBootValue"))
            } | Out-Null
        }

        if (& $hasModule 'health') {
            Invoke-SafeModule -Category 'System Health' -Script {
                $pending = $false
                $pendingPaths = @(
                    'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending',
                    'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired'
                )
                foreach ($path in $pendingPaths) {
                    if (Test-Path $path) { $pending = $true }
                }
                if (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -Name PendingFileRenameOperations -ErrorAction SilentlyContinue) {
                    $pending = $true
                }
                $records.Add((New-InventoryRecord `
                    -Category 'System Health' `
                    -ItemName 'Windows' `
                    -Metric 'Pending Restart' `
                    -Value $pending `
                    -Status $(if ($pending) { 'Warning' } else { 'Collected' }) `
                    -Error $(if ($pending) { 'A restart is pending and should be reviewed.' } else { '' })))
                $timeService = Get-Service W32Time -ErrorAction SilentlyContinue
                $criticalEvents = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; Level = 1; StartTime = (Get-Date).AddDays(-7) } -MaxEvents 20 -ErrorAction SilentlyContinue)
                $eventSummary = @($criticalEvents | Select-Object -First 3 | ForEach-Object {
                    "$($_.TimeCreated.ToString('yyyy-MM-dd HH:mm')) $($_.ProviderName)"
                }) -join '; '
                $records.Add((New-InventoryRecord `
                    -Category 'System Health' `
                    -ItemName 'Windows health' `
                    -Metric 'Time / critical events' `
                    -Value "Time service: $($timeService.Status); Critical events (7 days): $($criticalEvents.Count); $eventSummary" `
                    -Status $(if ($criticalEvents.Count -gt 0) { 'Warning' } else { 'Collected' }) `
                    -Error $(if ($criticalEvents.Count -gt 0) { 'Review recent critical system events.' } else { '' })))
            } | Out-Null
        }

        $records
        } -ArgumentList `
            ((@($SelectedModules) | ConvertTo-Json -Compress)), `
            ((@($ServiceNames) | ConvertTo-Json -Compress))
    } catch {
        $message = $_.Exception.Message
        $status = if ($message -match 'Access is denied|access denied|AccessDenied') {
            'Access Denied'
        } elseif ($message -match 'WinRM|WS-Management|RPC server|network path|timed out|timeout|DNS|name.*resolved') {
            'Connection Failed'
        } else {
            'Query Failed'
        }
        $categoryMap = @{
            operatingSystem = 'Windows OS'
            windowsUpdates = 'Windows Updates'
            hardware = 'CPU and RAM'
            storage = 'Disk and Partitions'
            network = 'Network'
            services = 'Services'
            security = 'Security'
            health = 'System Health'
        }
        foreach ($module in $SelectedModules) {
            [pscustomobject]@{
                ComputerName = $ComputerName
                CollectedAt = (Get-Date).ToUniversalTime().ToString('o')
                Category = $(if ($categoryMap.ContainsKey($module)) { $categoryMap[$module] } else { $module })
                ItemName = 'Remote collection'
                Metric = 'Collection'
                Value = ''
                Unit = ''
                Status = $status
                Error = $message
            }
        }
    }
}

Export-ModuleMember -Function Get-RemoteSystemInventory
