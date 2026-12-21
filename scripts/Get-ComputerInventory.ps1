[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $ComputerName,
    [Parameter(Mandatory)] [string[]] $SelectedModules,
    [object[]] $Profiles = @(),
    [string[]] $ServiceNames = @(),
    [Parameter(Mandatory)] [int] $OperationTimeoutSeconds,
    [Parameter(Mandatory)] [int] $ConnectionTimeoutSeconds,
    [switch] $FindSimilar,
    [switch] $AllInstalled
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot '..\modules\ApplicationInventory.psm1') -Force
if ($SelectedModules -notcontains 'applications' -or $SelectedModules.Count -gt 1) {
    Import-Module (Join-Path $PSScriptRoot '..\modules\SystemInventory.psm1') -Force
}

if ($SelectedModules -contains 'applications') {
    $applicationResults = @(
        Get-RemoteApplicationInventory `
        -ComputerName $ComputerName `
        -Profiles $Profiles `
        -OperationTimeoutSeconds $OperationTimeoutSeconds `
        -ConnectionTimeoutSeconds $ConnectionTimeoutSeconds `
        -FindSimilar:$FindSimilar `
        -AllInstalled:$AllInstalled
    )

    $canonicalResults = @(
        $applicationResults | Group-Object {
            if (-not [string]::IsNullOrWhiteSpace([string]$_.RequestedName)) {
                'name:' + [string]$_.RequestedName.Trim().ToLowerInvariant()
            } elseif (-not [string]::IsNullOrWhiteSpace([string]$_.ProfileId)) {
                'id:' + [string]$_.ProfileId.Trim().ToLowerInvariant()
            } else {
                'unknown:' + [guid]::NewGuid().ToString('N')
            }
        } | ForEach-Object {
            $_.Group |
                Sort-Object @{ Expression = {
                    switch ([string]$_.Status) {
                        'Installed' { 0; break }
                        'Multiple Matches' { 1; break }
                        'Similar Name Found' { 2; break }
                        'Connection Failed' { 4; break }
                        'Access Denied' { 4; break }
                        'Query Failed' { 4; break }
                        default { 3 }
                    }
                } } |
                Select-Object -First 1
        }
    )

    $canonicalResults
    if (-not $AllInstalled) {
        foreach ($profile in @($Profiles)) {
            $profileName = [string]$profile.displayName
            $profileId = [string]$profile.id
            $profileFound = $canonicalResults | Where-Object {
                ([string]$_.RequestedName -eq $profileName) -or
                ([string]$_.ProfileId -eq $profileId)
            }
            if (-not $profileFound) {
                [pscustomobject]@{
                    ComputerName = $ComputerName
                    CollectedAt = (Get-Date).ToUniversalTime().ToString('o')
                    Category = 'Application Inventory'
                    ProfileId = $profileId
                    RequestedName = $profileName
                    ApplicationName = $profileName
                    Version = ''
                    Publisher = ''
                    InstallDate = ''
                    Architecture = ''
                    RegistryPath = ''
                    Status = 'Not Installed'
                    Error = 'The application was not found in the uninstall registry or installed-program inventory.'
                }
            }
        }
    }
}

$systemModules = [string[]]@($SelectedModules | Where-Object { $_ -ne 'applications' })
if ($systemModules.Count -gt 0) {
    Get-RemoteSystemInventory `
        -ComputerName $ComputerName `
        -SelectedModules $systemModules `
        -ServiceNames $ServiceNames `
        -OperationTimeoutSeconds $OperationTimeoutSeconds `
        -ConnectionTimeoutSeconds $ConnectionTimeoutSeconds
}
