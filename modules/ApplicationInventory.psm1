function Get-RemoteApplicationInventory {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $ComputerName,

        [Parameter(Mandatory)]
        [object[]] $Profiles,

        [Parameter(Mandatory)]
        [int] $OperationTimeoutSeconds,

        [Parameter(Mandatory)]
        [int] $ConnectionTimeoutSeconds,

        [switch] $FindSimilar,

        [switch] $AllInstalled
    )

    $sessionOption = New-PSSessionOption `
        -OpenTimeout ([TimeSpan]::FromSeconds($ConnectionTimeoutSeconds).TotalMilliseconds) `
        -OperationTimeout ([TimeSpan]::FromSeconds($OperationTimeoutSeconds).TotalMilliseconds)

    try {
        $collectedAt = (Get-Date).ToUniversalTime().ToString('o')
        $remoteResult = Invoke-Command -ComputerName $ComputerName -SessionOption $sessionOption -ErrorAction Stop -ScriptBlock {
            param($RequestedProfiles, $IncludeAll, $IncludeSimilarNames)

            $installedApplications = @(
                $uninstallSubKey = 'SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'
                $registryLocations = @(
                    [pscustomobject]@{ Hive = [Microsoft.Win32.RegistryHive]::LocalMachine; View = [Microsoft.Win32.RegistryView]::Registry64; Architecture = 'x64/Native'; Root = 'HKLM' },
                    [pscustomobject]@{ Hive = [Microsoft.Win32.RegistryHive]::LocalMachine; View = [Microsoft.Win32.RegistryView]::Registry32; Architecture = 'x86'; Root = 'HKLM' },
                    [pscustomobject]@{ Hive = [Microsoft.Win32.RegistryHive]::CurrentUser; View = [Microsoft.Win32.RegistryView]::Default; Architecture = 'Current User'; Root = 'HKCU' }
                )

                foreach ($location in $registryLocations) {
                    $baseKey = $null
                    $uninstallKey = $null
                    try {
                        $baseKey = [Microsoft.Win32.RegistryKey]::OpenBaseKey($location.Hive, $location.View)
                        $uninstallKey = $baseKey.OpenSubKey($uninstallSubKey, $false)
                        if (-not $uninstallKey) {
                            continue
                        }

                        foreach ($subKeyName in $uninstallKey.GetSubKeyNames()) {
                            $applicationKey = $null
                            try {
                                $applicationKey = $uninstallKey.OpenSubKey($subKeyName, $false)
                                if (-not $applicationKey) {
                                    continue
                                }
                                $displayName = [string]$applicationKey.GetValue('DisplayName')
                                if ([string]::IsNullOrWhiteSpace($displayName)) {
                                    continue
                                }

                                [pscustomobject]@{
                                    ApplicationName = $displayName
                                    Version = [string]$applicationKey.GetValue('DisplayVersion')
                                    Publisher = [string]$applicationKey.GetValue('Publisher')
                                    InstallDate = [string]$applicationKey.GetValue('InstallDate')
                                    Architecture = [string]$location.Architecture
                                    RegistryPath = "$($location.Root)\$uninstallSubKey\$subKeyName"
                                }
                            } finally {
                                if ($applicationKey) {
                                    $applicationKey.Dispose()
                                }
                            }
                        }
                    } finally {
                        if ($uninstallKey) {
                            $uninstallKey.Dispose()
                        }
                        if ($baseKey) {
                            $baseKey.Dispose()
                        }
                    }
                }

                foreach ($view in @([Microsoft.Win32.RegistryView]::Registry64, [Microsoft.Win32.RegistryView]::Registry32)) {
                    $usersRoot = $null
                    try {
                        $usersRoot = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::Users, $view)
                        foreach ($userSid in $usersRoot.GetSubKeyNames()) {
                            if ($userSid -notmatch '^S-1-5-(18|19|20|21-)' ) {
                                continue
                            }
                            $userUninstallKey = $null
                            try {
                                $userUninstallKey = $usersRoot.OpenSubKey("$userSid\$uninstallSubKey", $false)
                                if (-not $userUninstallKey) {
                                    continue
                                }
                                foreach ($subKeyName in $userUninstallKey.GetSubKeyNames()) {
                                    $applicationKey = $null
                                    try {
                                        $applicationKey = $userUninstallKey.OpenSubKey($subKeyName, $false)
                                        if (-not $applicationKey) {
                                            continue
                                        }
                                        $displayName = [string]$applicationKey.GetValue('DisplayName')
                                        if ([string]::IsNullOrWhiteSpace($displayName)) {
                                            continue
                                        }
                                        [pscustomobject]@{
                                            ApplicationName = $displayName
                                            Version = [string]$applicationKey.GetValue('DisplayVersion')
                                            Publisher = [string]$applicationKey.GetValue('Publisher')
                                            InstallDate = [string]$applicationKey.GetValue('InstallDate')
                                            Architecture = if ($view -eq [Microsoft.Win32.RegistryView]::Registry32) { 'x86 / user' } else { 'x64 / user' }
                                            RegistryPath = "HKU\$userSid\$uninstallSubKey\$subKeyName"
                                        }
                                    } finally {
                                        if ($applicationKey) {
                                            $applicationKey.Dispose()
                                        }
                                    }
                                }
                            } finally {
                                if ($userUninstallKey) {
                                    $userUninstallKey.Dispose()
                                }
                            }
                        }
                    } finally {
                        if ($usersRoot) {
                            $usersRoot.Dispose()
                        }
                    }
                }

                foreach ($program in @(Get-CimInstance Win32_InstalledWin32Program -ErrorAction SilentlyContinue)) {
                    if ([string]::IsNullOrWhiteSpace([string]$program.Name)) {
                        continue
                    }
                    [pscustomobject]@{
                        ApplicationName = [string]$program.Name
                        Version = [string]$program.Version
                        Publisher = [string]$program.Vendor
                        InstallDate = [string]$program.InstallDate
                        Architecture = 'Installed program provider'
                        RegistryPath = 'Win32_InstalledWin32Program:' + [string]$program.MsiProductCode
                    }
                }
            ) | Sort-Object ApplicationName, Version, Publisher, Architecture, RegistryPath -Unique

            function ConvertTo-NormalizedApplicationName {
                param([string] $Value)
                (($Value -replace '[^A-Za-z0-9]+', ' ').Trim() -replace '\s+', ' ').ToLowerInvariant()
            }

            function Get-NameSimilarity {
                param([string] $Left, [string] $Right)

                $leftTokens = @(
                    $Left.ToLowerInvariant() -replace '[^a-z0-9]+', ' ' -split '\s+' |
                        Where-Object { $_ }
                )
                $rightTokens = @(
                    $Right.ToLowerInvariant() -replace '[^a-z0-9]+', ' ' -split '\s+' |
                        Where-Object { $_ }
                )
                if ($leftTokens.Count -eq 0 -or $rightTokens.Count -eq 0) {
                    return 0
                }

                $matchingTokens = @(
                    $leftTokens | Where-Object { $_ -in $rightTokens }
                ).Count
                $tokenScore = (2.0 * $matchingTokens) / ($leftTokens.Count + $rightTokens.Count)

                $leftCompact = $leftTokens -join ''
                $rightCompact = $rightTokens -join ''
                $prefixScore = if (
                    $leftCompact.StartsWith($rightCompact, [System.StringComparison]::Ordinal) -or
                    $rightCompact.StartsWith($leftCompact, [System.StringComparison]::Ordinal)
                ) {
                    [Math]::Min($leftCompact.Length, $rightCompact.Length) /
                        [Math]::Max($leftCompact.Length, $rightCompact.Length)
                } else {
                    0
                }

                [Math]::Max($tokenScore, $prefixScore)
            }

            if ($IncludeAll) {
                $RequestedProfiles = $installedApplications | Select-Object -Property `
                    @{ Name = 'id'; Expression = { 'all-installed:' + $_.ApplicationName } }, `
                    @{ Name = 'displayName'; Expression = { $_.ApplicationName } }, `
                    @{ Name = 'matchType'; Expression = { 'exact' } }, `
                    @{ Name = 'names'; Expression = { @($_.ApplicationName) } }, `
                    @{ Name = 'publishers'; Expression = { @() } }
            }

            $output = foreach ($profile in $RequestedProfiles) {
                $matches = foreach ($application in $installedApplications) {
                    $normalizedApplicationName = ConvertTo-NormalizedApplicationName $application.ApplicationName
                    $nameMatches = foreach ($name in @($profile.names)) {
                        $normalizedSearchName = ConvertTo-NormalizedApplicationName $name
                        switch ([string]$profile.matchType) {
                            'exact' {
                                [string]::Equals(
                                    [string]$application.ApplicationName,
                                    [string]$name,
                                    [System.StringComparison]::OrdinalIgnoreCase
                                )
                            }
                            'regex' {
                                [bool]([string]$application.ApplicationName -imatch [string]$name)
                            }
                            default {
                                -not [string]::IsNullOrWhiteSpace($normalizedSearchName) -and
                                    $normalizedApplicationName.Contains($normalizedSearchName)
                            }
                        }
                    }

                    $publisherMatches = $true
                    if (@($profile.publishers).Count -gt 0) {
                        $publisherMatches = @($profile.publishers | Where-Object {
                            ([string]$application.Publisher).IndexOf(
                                [string]$_,
                                [System.StringComparison]::OrdinalIgnoreCase
                            ) -ge 0
                        }).Count -gt 0
                    }

                    if ($nameMatches -contains $true -and $publisherMatches) {
                        $application
                    }
                }

                $matches = @($matches | Sort-Object ApplicationName, Version, Architecture -Unique)
                if ($matches.Count -eq 0) {
                    if ($IncludeSimilarNames) {
                        $similarCandidates = @(
                            foreach ($application in $installedApplications) {
                                $score = 0.0
                                foreach ($name in @($profile.names)) {
                                    $score = [Math]::Max(
                                        $score,
                                        (Get-NameSimilarity -Left $application.ApplicationName -Right $name)
                                    )
                                }
                                if ($score -ge 0.6) {
                                    Add-Member -InputObject $application -MemberType NoteProperty -Name Similarity -Value $score -Force
                                    $application
                                }
                            }
                        )
                        $similarMatches = @(
                            $similarCandidates |
                                Sort-Object Similarity -Descending |
                                Select-Object -First 5
                        )

                        if ($similarMatches.Count -gt 0) {
                            $similarMatch = $similarMatches | Select-Object -First 1
                            if ($similarMatch) {
                                [pscustomobject]@{
                                    ProfileId       = [string]$profile.id
                                    RequestedName   = [string]$profile.displayName
                                    ApplicationName = [string]$similarMatch.ApplicationName
                                    Version         = [string]$similarMatch.Version
                                    Publisher       = [string]$similarMatch.Publisher
                                    InstallDate     = [string]$similarMatch.InstallDate
                                    Architecture    = [string]$similarMatch.Architecture
                                    RegistryPath    = [string]$similarMatch.RegistryPath
                                    Status          = 'Similar Name Found'
                                    Error           = 'Exact configured name was not found. Review this suggested application.'
                                }
                            }
                            continue
                        }
                    }

                    [pscustomobject]@{
                        ProfileId       = [string]$profile.id
                        RequestedName   = [string]$profile.displayName
                        ApplicationName = [string]$profile.displayName
                        Version         = ''
                        Publisher       = ''
                        InstallDate     = ''
                        Architecture    = ''
                        RegistryPath    = ''
                        Status          = 'Not Installed'
                        Error           = ''
                    }
                    continue
                }

                $match = $matches | Select-Object -First 1
                if ($match) {
                    $installDate = ''
                    if ($match.InstallDate -match '^\d{8}$') {
                        try {
                            $installDate = [datetime]::ParseExact(
                                $match.InstallDate,
                                'yyyyMMdd',
                                [Globalization.CultureInfo]::InvariantCulture
                            ).ToString('yyyy-MM-dd')
                        } catch {
                            $installDate = $match.InstallDate
                        }
                    }

                    [pscustomobject]@{
                        ProfileId       = [string]$profile.id
                        RequestedName   = [string]$profile.displayName
                        ApplicationName = [string]$match.ApplicationName
                        Version         = [string]$match.Version
                        Publisher       = [string]$match.Publisher
                        InstallDate     = $installDate
                        Architecture    = [string]$match.Architecture
                        RegistryPath    = [string]$match.RegistryPath
                        Status          = if ($matches.Count -gt 1) { 'Multiple Matches' } else { 'Installed' }
                        Error           = ''
                    }
                }
            }

            $output
        } -ArgumentList (,$Profiles), ([bool]$AllInstalled), ([bool]$FindSimilar)

        foreach ($item in @($remoteResult)) {
            [pscustomobject]@{
                ComputerName    = $ComputerName
                CollectedAt     = $collectedAt
                Category        = 'Application Inventory'
                ProfileId       = $item.ProfileId
                RequestedName   = $item.RequestedName
                ApplicationName = $item.ApplicationName
                Version         = $item.Version
                Publisher       = $item.Publisher
                InstallDate     = $item.InstallDate
                Architecture    = $item.Architecture
                RegistryPath    = $item.RegistryPath
                Status          = $item.Status
                Error           = $item.Error
            }
        }
    } catch {
        $message = $_.Exception.Message
        $status = switch -Regex ($message) {
            'Access is denied|access denied|AccessDenied' { 'Access Denied'; break }
            'No such host|cannot resolve|DNS|name.*resolved' { 'Connection Failed'; break }
            'WinRM|WS-Management|RPC server|network path' { 'Connection Failed'; break }
            'timed out|timeout' { 'Connection Failed'; break }
            default { 'Query Failed' }
        }

        $targetProfiles = if ($AllInstalled) {
            @([pscustomobject]@{ id = 'all-installed'; displayName = 'All Installed Applications' })
        } else {
            $Profiles
        }

        foreach ($profile in $targetProfiles) {
            [pscustomobject]@{
                ComputerName    = $ComputerName
                CollectedAt     = (Get-Date).ToUniversalTime().ToString('o')
                Category        = 'Application Inventory'
                ProfileId       = [string]$profile.id
                RequestedName   = [string]$profile.displayName
                ApplicationName = ''
                Version         = ''
                Publisher       = ''
                InstallDate     = ''
                Architecture    = ''
                RegistryPath    = ''
                Status          = $status
                Error           = $message
            }
        }
    }
}

Export-ModuleMember -Function Get-RemoteApplicationInventory
