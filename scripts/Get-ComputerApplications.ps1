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

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot '..\modules\ApplicationInventory.psm1') -Force

Get-RemoteApplicationInventory `
    -ComputerName $ComputerName `
    -Profiles $Profiles `
    -OperationTimeoutSeconds $OperationTimeoutSeconds `
    -ConnectionTimeoutSeconds $ConnectionTimeoutSeconds `
    -FindSimilar:$FindSimilar `
    -AllInstalled:$AllInstalled
